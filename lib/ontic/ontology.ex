defmodule Ontic.Ontology do
  @moduledoc """
  What Ontic knows about the owner's work, as facts with sources.

  A fact is a statement in the Wikidata sense: a subject node, a predicate
  that names an approved link kind, and an object node or a value, with its
  own sources, world time (`valid_from`, `valid_to`) and review state.
  Several values may coexist. The rules, each one function here and each
  one ledger change (`Ontic.Ledger.transact/4`) that names its actor:

    * `assert/3` takes a transaction-scoped advisory lock on (subject,
      predicate), so concurrent writers see each other's facts. It refuses a
      predicate that is not an approved link kind. An equal standing fact
      gains only the sources it lacks, so each fact exists once with all its
      sources. A different value for a single-valued link kind keeps both
      facts readable with status conflict and opens one conflict and one
      conflict pending item against each value that stands. Many-valued
      facts stand side by side.
    * `replace/4` lands in world-time order: the older value becomes
      replaced, with `valid_to` and `replaced_by_id` set, and stays
      readable. Replacing a fact the owner confirmed or corrected needs an
      evidence source from anyone but them; the new fact is then marked
      changed by an agent and one `agent_changed` item offers Override.
    * `correct/3` (Owner only) writes a confirmed fact naming the old one
      in `corrected_from_id` and citing their correction, and retires the old
      one with review corrected. Agent reads never return a retired row, so
      a corrected value, which may be a leaked secret, never reaches an
      agent again. `retract/3` (Owner only) takes a value back, puts back
      what it replaced, and keeps it from coming back without a newer
      source.
    * `put_away/3` (Owner only) takes many collected facts that no session
      looked up out of what agents read, in one change, without saying that
      they are wrong. Ontic does not collect them again.
    * Each fact that stops standing records why (`end_reason`), so the
      world-time timeline (`order!/4`) tells a superseded value from a
      conflict's loser.
    * `confirm/2`, `override/2`, `resolve_conflict/3` and `combine/3` are
      the owner's, each one change that settles its pending item. `confirm_all/2`
      confirms a reviewed list in one change, and `undo/2` reverts one of
      their fact changes, or their approval of a kind or link kind nothing uses
      yet, in a change that names it.
    * Conflicts stay true to the facts (ontic.ontology.req.conflicts_name_standing_facts):
      every open conflict names two facts that stand, and a standing fact
      reads conflict exactly when an open conflict names it. A write that
      replaces or retires a fact in an open conflict settles that conflict
      and its item in the same change, and when the other fact still stands
      against the fact that replaced it, one conflict opens between those
      two unless the owner kept both of them. Correcting a fact in conflict
      keeps the corrected value: each fact it was in conflict with reads
      replaced by it. Undo closes each conflict the undone change opened.
    * `source_gone/4` marks a source gone only on a second definite
      not-found from its origin a day after the first, read with its own
      domain's login, and `source_found/2` clears it. Facts keep their rows
      and read with the source-gone mark once every source they cite is gone.
    * `propose_kind/2` and `propose_link_kind/2` write proposed rows and one
      proposal item; only the owner approves, and nothing uses a proposed kind
      or link kind before that.
    * An agent actor carries its agent, session and turn, and a fact it
      creates cites a `harness_turn` source for that turn.
    * A value passes its link kind's `value_type` in one place, `object/2`,
      so every write stores a date, a number or an enum value one way.
    * A link of an irreflexive link kind never runs from a node to itself,
      and one of an acyclic link kind never closes a loop, wherever a link
      starts to stand: a new fact, Undo, Retract or Override. The acyclic
      check takes a lock on the predicate first. A node merge never refuses
      a link; a loop it closes opens a report item.

  Nodes are unique per kind, domain and normalized name, and resolve
  through their aliases (`node_named/3`; `create_node/2` returns the
  existing node). Close names of one domain by trigram similarity join the
  near-match review list (`near_matches/1`) until the owner merges them
  (`merge_nodes/3`, reversed by `unmerge/2`) or says Keep separate
  (`reject_merge/3`). Nothing merges nodes on similarity alone. Sources are pointers stored once per kind and locator,
  and no excerpt is longer than 280 characters. Refs are "f-" plus 6
  characters plus a check character (`Ontic.Ontology.Ref`).

  Reads (`neighbors/2`, `facts_for/2`, `explain/2`, `search/2`,
  `get/2`) take `as:`, whose view they answer for:

    * `{:agent, :work}`, the default: a session on a work profile. No
      retired row, and nothing in the personal domain: no personal node, no
      fact whose subject, object or project is personal, no source of a
      personal project. A node of a personal project counts as personal
      whatever its own domain says, so moving a project to personal hides
      its nodes and their facts at once.
    * `{:agent, :personal}`: a session on a personal profile, such as the
      chief of staff's. Both domains, no retired row.
    * `:owner`: their pages. Everything, retired history included.

  `neighbors/2` returns direct links only, at most 12 entries by default,
  folding whole kinds into counts, largest first, past the cap. `search/2`
  reads the whole graph through filters and a page cap, and says how many
  more matched, so no read dumps the graph. With `valid_at:`, `search/2`,
  `facts_for/2` and `neighbors/2` answer as the world stood then: facts not
  retired, standing or superseded, whose valid_from and valid_to hold that
  time. A fact that lost a conflict, or was retracted, overridden,
  combined or merged, records a change of belief and is in no snapshot.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [boolean: 1, list_of: 3, starts_with: 2]

  alias Ontic.{Instances, Ledger, Pending, People, PrWatcher, Repo}

  alias Ontic.Ontology.{
    Conflict,
    Derivation,
    Fact,
    FactSource,
    Kind,
    LinkKind,
    MergeRejection,
    Node,
    Numbered,
    PutAway,
    Qualifiers,
    Ref,
    Source
  }

  alias Ontic.Ontology.Sync
  alias Ontic.Ontology.Sync.{Said, Things}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Projects.Project

  @type actor :: Ledger.actor()
  @type scope :: :owner | {:agent, :work | :personal} | {:agent, :work, String.t()}
  @type source_spec :: %{
          optional(:source_id) => String.t(),
          optional(:kind) => atom() | String.t(),
          optional(:locator) => map(),
          optional(:url) => String.t(),
          optional(:title) => String.t(),
          optional(:observed_at) => DateTime.t(),
          optional(:excerpt) => String.t()
        }

  @db Application.compile_env(:ontic, :db, :postgres)

  @neighbor_cap 12
  @neighbor_max 500
  @search_limit 20
  @search_max 500
  @loop_depth 256
  @near_match_limit 200

  ## Kinds and link kinds

  @doc """
  Proposes a node kind: `key`, `label`, `family` and `glyph`. An agent's
  proposal is stored proposed with one proposal pending item; the owner's own
  is approved at once.
  """
  @spec propose_kind(actor(), map()) :: {:ok, Kind.t()} | {:error, term()}
  def propose_kind(actor, attrs) do
    propose(actor, Kind.changeset(%Kind{}, attrs), Kind, "kind_key", "the kind")
  end

  @doc """
  Proposes a link kind: `key`, `label`, `from_kinds`, `to_kinds`,
  `object` (node or value) and `cardinality` (one or many). As
  `propose_kind/2`.
  """
  @spec propose_link_kind(actor(), map()) :: {:ok, LinkKind.t()} | {:error, term()}
  def propose_link_kind(actor, attrs) do
    propose(
      actor,
      LinkKind.changeset(%LinkKind{}, attrs),
      LinkKind,
      "link_kind_key",
      "the link kind"
    )
  end

  @doc "Approves a proposed kind and settles its proposal item. Owner only."
  @spec approve_kind(actor(), String.t()) :: {:ok, Kind.t()} | {:error, term()}
  def approve_kind(actor, key), do: approve(actor, Kind, key, "kind_key")

  @doc "Approves a proposed link kind and settles its proposal item. Owner only."
  @spec approve_link_kind(actor(), String.t()) :: {:ok, LinkKind.t()} | {:error, term()}
  def approve_link_kind(actor, key), do: approve(actor, LinkKind, key, "link_kind_key")

  @doc "Every kind, in the order they were added."
  @spec kinds() :: [Kind.t()]
  def kinds, do: Repo.all(from k in Kind, order_by: [asc: k.inserted_at])

  @doc "Every link kind, in the order they were added."
  @spec link_kinds() :: [LinkKind.t()]
  def link_kinds, do: Repo.all(from k in LinkKind, order_by: [asc: k.inserted_at])

  defp propose(actor, changeset, schema, ref_key, what) do
    if changeset.valid? do
      status = if owner?(actor), do: :approved, else: :proposed
      label = Ecto.Changeset.get_field(changeset, :label)
      texts = changeset_texts(schema, changeset)

      transact(
        actor,
        "Proposed #{what} #{label}",
        fn change ->
          with {:ok, row} <-
                 changeset
                 |> Ecto.Changeset.change(Map.put(change.texts, :status, status))
                 |> Repo.insert() do
            if status == :proposed do
              Pending.open!(actor, %{
                kind: :proposal,
                summary: "#{Pending.who(actor)} proposes #{what}, #{row.label}.",
                refs: %{ref_key => row.key},
                offers: ["approve"]
              })
            end

            {:ok, row}
          end
        end,
        texts: texts
      )
    else
      {:error, changeset}
    end
  end

  defp changeset_texts(schema, changeset) do
    for field <- schema.__ledger__(:agent_writable),
        Map.has_key?(changeset.changes, field),
        into: %{},
        do: {field, {schema, field, Ecto.Changeset.get_change(changeset, field)}}
  end

  defp approve(actor, schema, key, ref_key) do
    with :ok <- owner_only(actor) do
      case Repo.get_by(schema, key: key) do
        nil ->
          {:error, {:unknown, key}}

        %{status: :approved} = row ->
          {:ok, row}

        row ->
          transact(actor, "Approved #{row.label}", fn change ->
            row = row |> Ecto.Changeset.change(status: :approved) |> Repo.update!()

            for item <- Pending.open_for(:proposal, ref_key, key),
                do: Pending.settle!(change, item, "Approved #{row.label}.")

            {:ok, row}
          end)
      end
    end
  end

  ## Nodes

  @doc """
  The node of `kind` named `name`, created when none matches. A name
  matches a standing node of that kind with the same normalized name, or
  one alias of exactly one standing node (`node_named/3`), in the new
  node's domain only: each domain has an entry of its own, since a fact on
  the other domain's entry would be read there. Attributes: `kind`, `name`, `aliases`, `props`,
  `project_id` and `domain` (default: the project's domain, else
  personal). Two concurrent creates of one name give one node. A pull
  request is named by its repository and number (`Ontic.Ontology.Numbered`).
  """
  @spec create_node(actor(), map()) :: {:ok, Node.t()} | {:error, term()}
  def create_node(actor, attrs) do
    attrs = Map.new(attrs)
    kind = to_string(Map.fetch!(attrs, :kind))
    name = Numbered.name(kind, Map.fetch!(attrs, :name), Map.get(attrs, :project_id))

    with {:ok, _kind} <- approved_kind(kind),
         {:ok, domain} <- node_domain(attrs) do
      case node_named(kind, name, domain: domain, domain_only: true) do
        %Node{} = node ->
          {:ok, node}

        nil ->
          texts = %{
            name: {Node, :name, name},
            aliases: {Node, :aliases, Map.get(attrs, :aliases, [])},
            props: {Node, :props, own_props(kind, Map.get(attrs, :props, %{}))}
          }

          transact(
            actor,
            "Added #{kind} #{name}",
            fn change ->
              with {:ok, domain} <- creation_domain(kind, attrs, domain) do
                {:ok,
                 insert_own_node!(%{
                   kind_key: kind,
                   name: change.texts.name,
                   aliases: change.texts.aliases,
                   props: change.texts.props,
                   domain: domain,
                   project_id: Map.get(attrs, :project_id)
                 })}
              end
            end,
            texts: texts
          )
      end
    end
  end

  defp own_props("artifact", props), do: Ontic.Artifacts.stored(props)
  defp own_props(_kind, props), do: props

  # Domain sync may have committed since the optimistic name lookup.
  defp creation_domain("decision", %{project_id: id} = attrs, _) when is_binary(id) do
    lock_owner!(id)
    node_domain(attrs)
  end

  defp creation_domain(_, _, domain), do: {:ok, domain}

  @doc """
  Stores `props` as the node's whole props, under a change of its own: what
  the turn check learned when a later turn made an artifact again. Equal
  props write nothing.
  """
  @spec put_props(actor(), Node.t(), map()) :: {:ok, Node.t()} | {:error, term()}
  def put_props(_actor, %Node{props: props} = node, props), do: {:ok, node}

  def put_props(actor, %Node{} = node, props) do
    transact(
      actor,
      "Updated #{node.kind_key} #{node.name}",
      fn change ->
        node |> Ecto.Changeset.change(props: change.texts.props) |> Repo.update()
      end,
      texts: %{props: {Node, :props, props}}
    )
  end

  @doc """
  The standing node of `kind` that `name` names, or nil: the node whose
  normalized name it is, else the one node holding it as an alias. An alias
  that two standing nodes hold names neither, so the near-match list asks
  about them instead. Every lookup of a node by kind and name goes through
  here. Options:

    * `:domain` - the domain to look in first. A node of the other domain
      answers only by its exact name and only when none of this domain
      does, so a caller that must stay in its domain, such as the backfill
      merge, sees the name is taken there and refuses. Its aliases never
      answer.
    * `:domain_only` - skip the exact-name fallback to another domain.
    * `:project_id` - restrict decisions to this project and domain.
    * `:aliases` - false to match names only (default true).
    * `:except` - a node id to leave out.
  """
  @spec node_named(String.t() | atom(), String.t(), keyword()) :: Node.t() | nil
  def node_named(kind, name, opts \\ []) when is_binary(name) do
    kind = to_string(kind)
    name_key = Node.normalize(name)

    standing =
      from n in Node,
        where: n.kind_key == ^kind and is_nil(n.retired_at),
        order_by: [asc: n.inserted_at]

    standing =
      case opts[:except] do
        nil -> standing
        id -> where(standing, [n], n.id != ^id)
      end

    aliases? = Keyword.get(opts, :aliases, true)

    passes =
      case {kind, opts[:project_id], opts[:domain]} do
        {"decision", id, domain} when is_binary(id) and not is_nil(domain) ->
          [{where(standing, [n], n.project_id == ^id and n.domain == ^domain), aliases?}]

        {_, _, nil} ->
          [{standing, aliases?}]

        {_, _, domain} ->
          local = {where(standing, [n], n.domain == ^domain), aliases?}
          if opts[:domain_only], do: [local], else: [local, {standing, false}]
      end

    Enum.find_value(passes, fn {scoped, aliases?} ->
      Repo.one(from n in scoped, where: n.name_key == ^name_key, limit: 1) ||
        if(aliases?, do: by_alias(scoped, name_key))
    end)
  end

  defp by_alias(query, name_key) do
    case Repo.all(from n in query, where: ^name_key in n.alias_keys) do
      [] ->
        nil

      [node] ->
        node

      # Several go by it. The one that a thing of this very name was merged into has it.
      [%{kind_key: kind, domain: domain} | _] = nodes ->
        into = merged_name(kind, name_key, domain)
        into && Enum.find(nodes, &(&1.id == into.id))
    end
  end

  # The standing thing that the last one of this name was merged into, or nil.
  defp merged_name(kind, name_key, domain) do
    Repo.one(
      from n in Node,
        where: n.kind_key == ^kind and n.name_key == ^name_key and n.domain == ^domain,
        where: not is_nil(n.merged_into_id),
        order_by: [desc: n.retired_at, desc: n.inserted_at],
        limit: 1
    )
    |> survivor(20)
  end

  defp survivor(%Node{merged_into_id: "" <> _ = into}, left) when left > 0,
    do: survivor(Repo.get(Node, into), left - 1)

  defp survivor(%Node{retired_at: nil} = node, _left), do: node
  defp survivor(_none, _left), do: nil

  @doc false
  # Inserts a node, or returns the standing node of that kind and normalized
  # name when one exists or a concurrent create wins. Agreement topics
  # stay in their project and domain. A project or repository looks in this domain
  # first, else in the other, whose node callers adopt or step around. Inside a
  # ledger change. The lock on kind and name serializes creates across
  # domains, which the index alone no longer does.
  def insert_node!(attrs) do
    if attrs.kind_key == "decision", do: lock_owner!(attrs[:project_id])
    insert_locked_node!(attrs, domain_only: attrs.kind_key == "artifact")
  end

  # Never answers with the other domain's node.
  defp insert_own_node!(attrs, topic_project_id \\ nil),
    do: insert_locked_node!(attrs, domain_only: true, project_id: topic_project_id)

  defp insert_locked_node!(attrs, opts) do
    if attrs.kind_key == "decision" do
      lock_projects!([attrs[:project_id]])
    end

    name_key = Node.normalize(attrs.name)
    Repo.advisory_lock!("node_name:#{attrs.kind_key}:#{name_key}")

    # A domain update can make a unique decision alias visible while
    # creation waits for the owner lock. Repeat the lookup in that domain.
    case node_named(attrs.kind_key, attrs.name,
           domain: attrs[:domain],
           project_id: opts[:project_id],
           domain_only: opts[:domain_only],
           aliases: attrs.kind_key == "decision"
         ) do
      %Node{} = node -> node
      nil -> merged_away(attrs, name_key) || insert_new_node!(attrs, name_key)
    end
  end

  # What was merged into one is one, so its old name makes no second thing. A project has a node
  # of its own, though, and takes no other one's.
  defp merged_away(%{kind_key: "decision"}, _name_key), do: nil

  defp merged_away(%{kind_key: kind, domain: "" <> _ = domain}, name_key),
    do: merged_away(%{kind_key: kind, domain: String.to_existing_atom(domain)}, name_key)

  defp merged_away(attrs, name_key) do
    with domain when not is_nil(domain) <- attrs[:domain],
         %Node{} = into <- merged_name(attrs.kind_key, name_key, domain),
         false <- Repo.exists?(from p in Project, where: p.node_id == ^into.id),
         do: into,
         else: (_ -> nil)
  end

  defp insert_new_node!(attrs, name_key) do
    Repo.insert!(
      struct!(
        Node,
        Map.merge(attrs, %{
          name_key: name_key,
          alias_keys: Node.alias_keys(Map.get(attrs, :aliases) || []),
          home_instance_id: Instances.local!().id
        })
      ),
      on_conflict: :nothing
    )

    node_named(attrs.kind_key, attrs.name,
      domain: attrs[:domain],
      project_id: attrs[:project_id],
      aliases: false
    )
  end

  @doc "Retires a node, so no agent read returns it. Owner only."
  @spec retire_node(actor(), String.t()) :: {:ok, Node.t()} | {:error, term()}
  def retire_node(actor, node_id) do
    with :ok <- owner_only(actor), %Node{retired_at: nil} = node <- Repo.get(Node, node_id) do
      transact(actor, "Retired #{node.name}", fn _change ->
        if node.kind_key == "decision", do: lock_fact_slot!(node.id, "note")
        node |> Ecto.Changeset.change(retired_at: now()) |> Repo.update()
      end)
    else
      %Node{} = node -> {:ok, node}
      nil -> {:error, :not_found}
      error -> error
    end
  end

  @doc """
  The near-match review list: pairs of standing nodes of one kind and one
  domain whose normalized names are close by trigram similarity, closest
  first, leaving out each pair the owner said is not the same
  (`reject_merge/3`) and each whose ticket ids, pull request numbers or
  repositories differ. Option `:kind` limits it to one kind. With
  `:project_id` or `:touched_ids`, at least one side must belong to that
  project or be among those ids. At most `:limit` pairs (200).

  It reads from that scoped side: each of its nodes finds its close names
  through the `nodes_name_trgm` index, and each pair is
  read once, lower id first, as Keep separate stores it.
  """
  @spec near_matches(keyword()) :: [%{a: Node.t(), b: Node.t(), similarity: float()}]
  def near_matches(opts \\ []) do
    Repo.all(
      from p in subquery(near_pairs(opts)),
        join: a in Node,
        on: a.id == p.lo,
        join: b in Node,
        on: b.id == p.hi,
        left_join: r in MergeRejection,
        on: r.node_a_id == p.lo and r.node_b_id == p.hi,
        where: is_nil(r.id),
        order_by: [desc: p.similarity, asc: p.lo, asc: p.hi],
        select: %{a: a, b: b, similarity: p.similarity}
    )
    |> Stream.reject(&Numbered.different?(&1.a.kind_key, &1.a.name_key, &1.b.name_key))
    |> Enum.take(Keyword.get(opts, :limit, @near_match_limit))
  end

  if @db == :sqlite do
    alias Ontic.Search.Sqlite

    defp near_pairs(opts), do: Node |> near_scope(opts) |> Sqlite.near_pairs()
  else
    defp near_pairs(opts) do
      import Ontic.Repo.Dialect, only: [greatest: 2, least: 2]

      from(a in Node,
        join: b in Node,
        on:
          b.kind_key == a.kind_key and b.domain == a.domain and b.id != a.id and
            fragment("? % ?", b.name_key, a.name_key),
        where: is_nil(a.retired_at) and is_nil(b.retired_at),
        distinct: true,
        select: %{
          lo: type(least(a.id, b.id), a.id),
          hi: type(greatest(a.id, b.id), a.id),
          similarity: type(fragment("similarity(?, ?)", a.name_key, b.name_key), :float)
        }
      )
      |> near_scope(opts)
    end
  end

  defp near_scope(query, opts) do
    query =
      case Keyword.fetch(opts, :kind) do
        {:ok, kind} -> where(query, [a], a.kind_key == ^to_string(kind))
        :error -> query
      end

    if Keyword.has_key?(opts, :project_id) or Keyword.has_key?(opts, :touched_ids) do
      project_id = opts[:project_id]
      touched = opts[:touched_ids] || []

      in_project =
        if project_id, do: dynamic([a], a.project_id == ^project_id), else: dynamic(false)

      where(query, ^dynamic([a], ^in_project or a.id in ^touched))
    else
      query
    end
  end

  ## Asserting facts

  @doc """
  Asserts a fact as `actor`. Attributes:

    * `subject_id` - the subject node;
    * `predicate` - an approved link kind's key;
    * `object_id` or `value` - a node, or a JSON value, as the link kind's
      object says;
    * `sources` - source specs (`%{kind:, locator:, url:, title:,
      observed_at:, excerpt:}`, or `%{source_id:, excerpt:}`);
    * `valid_from` - world time (default now);
    * `project_id` - the project the fact concerns;
    * `qualifiers` - how the statement holds, flat strings under the keys
      `Ontic.Ontology.Qualifiers` lists. They are set once: an equal
      standing fact with other qualifiers answers
      `{:error, {:qualifiers_differ, ref}}`, and an assert without them,
      or with only another `note`, adds sources and keeps the fact's own;
    * `replaces` - a fact id: the assert is `replace/4` with its sources as
      the evidence;
    * `derived_from` - refs or ids of the standing facts this one was
      derived from. Each must stand and be visible to the caller's view
      (option `:as`, by default `:owner` for the owner and `{:agent, :work}`
      for anyone else), or nothing is written:
      `{:error, {:unknown_premise, ref}}` or
      `{:error, {:premise_not_standing, ref}}`. The fact reads
      `needs_review` once one of them stops standing (`review_state/2`).

  Returns `{:ok, %{fact: fact, outcome: outcome, conflict: conflict}}`, where
  outcome is `:created`, `:merged` (an equal fact gained sources) or
  `:conflict`. Option `:refs` lists refs to try before random ones.
  """
  @spec assert(actor(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def assert(actor, attrs, opts \\ []) do
    attrs = Map.new(attrs)

    case Map.pop(attrs, :replaces) do
      {nil, attrs} ->
        do_assert(actor, attrs, opts)

      {fact_id, attrs} ->
        {sources, new} = Map.pop(attrs, :sources, [])
        replace(actor, fact_id, new, sources, opts)
    end
  end

  @doc """
  The qualifiers `actor` may write, cast (`Ontic.Ontology.Qualifiers.cast/1`).
  The role owner marks the owner's own words, so from anyone else it is
  `{:error, :owners_role}`.
  """
  @spec qualifiers(actor(), term()) :: {:ok, Qualifiers.t()} | {:error, term()}
  def qualifiers(actor, given) do
    with {:ok, qualifiers} <- Qualifiers.cast(given) do
      if String.downcase(qualifiers["role"] || "") == "owner" and not owner?(actor),
        do: {:error, :owners_role},
        else: {:ok, qualifiers}
    end
  end

  @doc "Checks the kinds a link allows, starting with its subject."
  @spec check_kinds(LinkKind.t(), String.t(), String.t() | nil) :: :ok | {:error, tuple()}
  def check_kinds(%LinkKind{} = link_kind, subject_kind, object_kind) do
    with :ok <- check_kind(link_kind.key, :from, subject_kind, link_kind.from_kinds) do
      case link_kind.object do
        :value -> :ok
        :node -> check_kind(link_kind.key, :to, object_kind, link_kind.to_kinds)
      end
    end
  end

  defp check_kind(_key, _side, _kind, []), do: :ok

  defp check_kind(key, side, kind, allowed) do
    if kind in allowed, do: :ok, else: {:error, {:kinds_outside_link, key, side, kind, allowed}}
  end

  @doc "Only the owner UI can record an owner decision. Agent choices remain advisory."
  def capture_agreement(actor, project, title, text, evidence, opts \\ [])

  def capture_agreement(:owner = actor, project, title, text, evidence, [])
      when is_map(evidence) do
    source = %{kind: :manual, locator: evidence, excerpt: text, title: "Decision in chat"}
    capture(actor, project, title, text, %{"role" => "owner"}, [source], [])
  end

  def capture_agreement(
        {:agent, agent_id, session_id, _} = actor,
        project,
        title,
        text,
        %{"role" => role} = attrs,
        opts
      )
      when role in ["provisional", "delegated"] do
    with %{project_id: pid, agent_id: ^agent_id, kind: kind} when pid == project.id <-
           Repo.get(Ontic.Sessions.Session, session_id),
         true <-
           role == "provisional" or (kind == :chat and agent_id == project.lead_agent_id) or
             kind == :worker,
         {:ok, qualifiers} <- Qualifiers.cast(Map.take(attrs, ["role", "note"])),
         true <- role == "provisional" or Map.has_key?(qualifiers, "note"),
         {:ok, support} <- premises(actor, opts[:derived_from], opts) do
      capture(actor, project, title, text, qualifiers, turn_source(actor, nil), support)
    else
      _ -> {:error, :invalid_agreement}
    end
  end

  def capture_agreement(_, _, _, _, _, _), do: {:error, :invalid_agreement}

  @doc """
  Writes one sentence a person or an agent wants kept (ontic.ontology.req.remember):
  a `decision` as the agreement of its own decision node, a `rule`, a `trap` or
  a plain `note` as a note on the project, or on the shared `Everywhere` note
  without one. `attrs` takes `:text`, `:type`, `:why`, `:project`, `:domain`
  (used without a project), `:sources` and `:replaces`, the standing facts the
  sentence takes the place of.

  The owner's sentence is confirmed. An equal standing one gains the source, and
  the owner's word confirms it. An agent never ends what the owner wrote or
  confirmed (`{:error, {:owners_words, fact}}`), nor a fact that waits for their
  answer (`{:error, {:waits, fact}}`). All of it is one change, so one `undo/2`.
  """
  @spec remember(actor(), map()) :: {:ok, map()} | {:error, term()}
  def remember(actor, %{text: text, type: type} = attrs) do
    project = attrs[:project]
    replaces = attrs[:replaces] || []
    sources = (attrs[:sources] || []) ++ turn_source(actor, nil)

    agreement? =
      project != nil and
        (type == "decision" or Enum.any?(replaces, &(&1.predicate == "agreement")))

    with {:ok, qualifiers} <- Qualifiers.cast(sentence_qualifiers(actor, type, attrs[:why])),
         :ok <- screen_agreement([text, qualifiers["note"] || "none", Jason.encode!(sources)]),
         :ok <- may_replace(actor, replaces) do
      transact(actor, "Remembered: #{String.slice(text, 0, 120)}", fn change ->
        if agreement?, do: lock_decisions!(project.id), else: lock_owner!(project && project.id)

        with {:ok, node, predicate} <- sentence_slot(actor, type, text, project, attrs[:domain]),
             lock_fact_slot!(node.id, predicate),
             :ok <- not_retracted_by_owner(actor, node.id, predicate, text, sources),
             :ok <- may_replace(actor, Enum.map(replaces, &Repo.get!(Fact, &1.id))) do
          write = fn ->
            write_sentence!(actor, change, node, predicate, replaces, %{
              text: text,
              qualifiers: qualifiers,
              project_id: project && project.id,
              sources: sources
            })
          end

          if agreement?,
            do: Ontic.Ontology.Impact.changing(project.id, change.id, write),
            else: write.()
        end
      end)
    end
  end

  # Where a sentence without a project is kept: one note in each domain, never the
  # other domain's, since its readers would see the sentence.
  @everywhere "Everywhere"

  defp sentence_qualifiers(actor, "decision", why),
    do: %{"role" => if(owner?(actor), do: "owner", else: "delegated"), "note" => why}

  defp sentence_qualifiers(_actor, "note", why), do: %{"note" => why}
  defp sentence_qualifiers(_actor, type, why), do: %{"role" => type, "note" => why}

  # A decision is named by its sentence, cut short unless another decision
  # already has the short name.
  defp sentence_slot(actor, "decision", text, project, domain) do
    named = fn name ->
      insert_own_node!(
        %{
          kind_key: "decision",
          project_id: project && project.id,
          name: name,
          domain: (project && project.domain) || domain
        },
        project && project.id
      )
    end

    key = object_key({:value, text})

    free? = fn node ->
      Enum.all?(standing_facts(node.id, "agreement"), &(&1.object_key == key))
    end

    short = named.(String.slice(text, 0, 100))
    node = if free?.(short), do: short, else: named.(text)

    cond do
      node.project_id != (project && project.id) -> {:error, :decision_changed}
      free?.(node) or owner?(actor) -> {:ok, node, "agreement"}
      true -> {:error, {:decided, hd(standing_facts(node.id, "agreement"))}}
    end
  end

  defp sentence_slot(_actor, _type, _text, %{node_id: id}, _domain) when is_binary(id),
    do: {:ok, Repo.get!(Node, id), "note"}

  defp sentence_slot(_actor, _type, _text, project, domain) do
    node =
      insert_own_node!(%{
        kind_key: "note",
        project_id: project && project.id,
        name: @everywhere,
        domain: (project && project.domain) || domain
      })

    {:ok, node, "note"}
  end

  defp not_retracted_by_owner(actor, node_id, predicate, text, sources) do
    if owner?(actor),
      do: :ok,
      else: not_retracted(node_id, predicate, object_key({:value, text}), sources)
  end

  defp write_sentence!(actor, change, node, predicate, replaces, sentence) do
    at = now()
    key = object_key({:value, sentence.text})
    standing = standing_facts(node.id, predicate)
    equal = Enum.find(standing, &(&1.object_key == key))

    # Only the owner reaches a decision that already says something else.
    ended = if predicate == "agreement", do: standing -- List.wrap(equal), else: []

    ended =
      (ended ++ Enum.map(replaces, &Repo.get!(Fact, &1.id)))
      |> Enum.uniq_by(& &1.id)
      |> Enum.reject(&(equal != nil and &1.id == equal.id))
      |> Enum.map(&end_agreement(&1, at))

    fact =
      cond do
        equal == nil ->
          insert_fact!(%{
            subject_id: node.id,
            predicate: predicate,
            object: {:value, sentence.text},
            project_id: sentence.project_id,
            qualifiers: sentence.qualifiers,
            valid_from: at,
            status: :current,
            review: if(owner?(actor), do: :confirmed, else: :unreviewed)
          })

        owner?(actor) and not protected?(equal) ->
          equal |> Ecto.Changeset.change(review: :confirmed) |> Repo.update!()

        true ->
          equal
      end

    Enum.each(ended, &link_successor(&1, fact))
    cite!(fact, sentence.sources)

    for old <- Enum.uniq_by(ended, &{&1.subject_id, &1.predicate}),
        do: settle_conflicts!(actor, change, old.subject_id, old.predicate)

    {:ok,
     %{
       fact: Repo.get!(Fact, fact.id),
       replaced: ended,
       outcome: if(equal, do: :merged, else: :created),
       change_id:
         if(equal != nil and equal.review == fact.review and ended == [],
           do: nil,
           else: change.id
         )
     }}
  end

  defp may_replace(actor, facts) do
    Enum.find_value(facts, :ok, fn fact ->
      cond do
        not Fact.standing?(fact) -> {:error, :not_standing}
        owner?(actor) -> nil
        fact.status == :conflict or fact.agent_changed -> {:error, {:waits, fact}}
        owners_words?(fact) -> {:error, {:owners_words, fact}}
        true -> nil
      end
    end)
  end

  @doc "Whether the owner wrote or confirmed a fact, so no agent may end it by itself."
  @spec owners_words?(Fact.t()) :: boolean()
  def owners_words?(%Fact{} = fact) do
    protected?(fact) or
      Repo.exists?(
        from r in "change_rows",
          join: c in Ledger.Change,
          on: c.id == r.change_id,
          where: r.table_name == "facts" and r.op == "INSERT" and r.row_id == ^fact.id,
          where: c.actor_kind in ^Ontic.Compat.LegacyOwner.spellings("owner")
      )
  end

  @doc false
  # Writes a confirmed decision node + agreement fact inside an existing owner
  # Ledger.transact change (used by `Ontic.Ontology.DecisionAsk` so answering a
  # decision_ask hold records the agreement and settles the hold atomically).
  def record_decision_agreement_in_tx!(change, %{
        actor: actor,
        project: project,
        domain: domain,
        title: title,
        text: text,
        qualifiers: qualifiers,
        sources: sources
      }) do
    with :ok <- owner_only(actor),
         :ok <-
           screen_agreement([title, text, qualifiers["note"] || "none", Jason.encode!(sources)]),
         {:ok, _} <- approved_link_kind("agreement") do
      project_id = project && project.id
      lock_decisions!(project_id)

      node =
        insert_own_node!(
          %{
            kind_key: "decision",
            project_id: project_id,
            name: title,
            domain: domain
          },
          project_id
        )

      lock_fact_slot!(node.id, "agreement")

      write_fn = fn ->
        at = now()

        # End the standing one first. The owner may choose the same words again.
        ended = for old <- standing_facts(node.id, "agreement"), do: end_agreement(old, at)

        fact =
          insert_fact!(%{
            subject_id: node.id,
            predicate: "agreement",
            object: {:value, text},
            project_id: project_id,
            qualifiers: qualifiers,
            valid_from: at,
            status: :current,
            review: :confirmed
          })

        Enum.each(ended, &link_successor(&1, fact))

        cite!(fact, sources)
        {:ok, %{node: node, fact: fact, change_id: change.id}}
      end

      if project_id do
        Ontic.Ontology.Impact.changing(project_id, change.id, write_fn)
      else
        write_fn.()
      end
    end
  end

  defp capture(actor, project, title, text, qualifiers, sources, support) do
    with :ok <-
           screen_agreement([title, text, qualifiers["note"] || "none", Jason.encode!(sources)]),
         {:ok, _} <- approved_link_kind("agreement") do
      Ledger.transact(actor, "Recorded a project decision", fn change ->
        lock_decisions!(project.id)

        node =
          insert_own_node!(
            %{
              kind_key: "decision",
              project_id: project.id,
              name: title,
              domain: project.domain
            },
            project.id
          )

        lock_fact_slot!(node.id, "agreement")

        with true <- node.project_id == project.id and node.domain == project.domain,
             %{domain: domain} when domain == project.domain <- Repo.get(Project, project.id),
             :ok <-
               if(owner?(actor),
                 do: :ok,
                 else: not_retracted(node.id, "agreement", object_key({:value, text}), sources)
               ),
             {:ok, prior} <- prior_inference(actor, standing_facts(node.id, "agreement")) do
          Ontic.Ontology.Impact.changing(project.id, change.id, fn ->
            at = now()
            ended = if prior, do: end_agreement(prior, at)

            fact =
              insert_fact!(%{
                subject_id: node.id,
                predicate: "agreement",
                object: {:value, text},
                project_id: project.id,
                qualifiers: qualifiers,
                valid_from: at,
                status: :current,
                review: if(owner?(actor), do: :confirmed, else: :unreviewed)
              })

            if ended, do: link_successor(ended, fact)
            cite!(fact, sources)
            derived!({:ok, %{fact: fact, change_id: change.id}}, support)
          end)
        else
          {:error, :retracted} = error -> error
          _ -> {:error, :decision_changed}
        end
      end)
      |> case do
        {:ok, {_, receipt}} -> {:ok, receipt}
        error -> error
      end
    end
  end

  defp prior_inference(_, []), do: {:ok, nil}

  defp prior_inference(:owner, [
         %Fact{review: :unreviewed, qualifiers: %{"role" => "provisional"}} = old
       ]),
       do: {:ok, old}

  defp prior_inference(_, _), do: {:error, :decision_changed}

  # End the inference first. The owner may choose precisely the same words.
  defp end_agreement(old, at) do
    old
    |> Ecto.Changeset.change(status: :replaced, valid_to: at, end_reason: :superseded)
    |> Repo.update!()
  end

  defp link_successor(old, fact) do
    old |> Ecto.Changeset.change(replaced_by_id: fact.id) |> Repo.update!()
  end

  defp screen_agreement(fields) do
    if Enum.all?(fields, &(is_binary(&1) and byte_size(&1) in 1..4096 and String.trim(&1) != "")) and
         Ontic.Secrets.screen(Enum.join(fields, "\n")) == :clean,
       do: :ok,
       else: {:error, :invalid_agreement}
  end

  defp do_assert(_, %{predicate: predicate}, _) when predicate in [:agreement, "agreement"],
    do: {:error, :reserved_agreement}

  defp do_assert(actor, attrs, opts) do
    with {:ok, link_kind} <- approved_link_kind(attrs[:predicate]),
         {:ok, subject} <- standing_node(attrs[:subject_id]),
         {:ok, object} <- object(link_kind, attrs),
         {:ok, qualifiers} <- qualifiers(actor, attrs[:qualifiers]),
         :ok <- check_kinds(link_kind, subject.kind_key, object_kind(object)),
         {:ok, premises} <- premises(actor, attrs[:derived_from], opts) do
      sources = Map.get(attrs, :sources, [])

      texts =
        object
        |> object_texts()
        |> Map.merge(source_texts(sources))
        |> Map.merge(qualifier_texts(qualifiers))

      transact(
        actor,
        "Asserted #{subject.name} #{link_kind.key} #{describe(object)}",
        fn change ->
          lock_fact_slot!(subject.id, link_kind.key)
          object = screened_object(object, change.texts)
          sources = screened_sources(sources, change.texts)
          attrs = Map.put(attrs, :qualifiers, screened_qualifiers(change.texts))
          key = object_key(object)
          standing = standing_facts(subject.id, link_kind.key)

          case Enum.find(standing, &(&1.object_key == key)) do
            %Fact{} = equal ->
              with :ok <- same_qualifiers(equal, attrs.qualifiers) do
                cite!(equal, sources)
                {:ok, %{fact: equal, outcome: :merged, conflict: nil}}
              end

            nil ->
              with :ok <- not_put_away(actor, opts, subject.id, link_kind.key),
                   :ok <- not_retracted(subject.id, link_kind.key, key, sources) do
                assert_new(actor, attrs, link_kind, subject, object, sources, standing, opts)
              end
          end
          |> derived!(premises)
        end,
        texts: texts
      )
    end
  end

  # Qualifiers are set once: an assert that names other qualifiers for a
  # standing statement is refused rather than changing them on a merge, so
  # a merge never rewrites a fact and Undo never has to. One that names
  # none only adds its sources. A note is commentary, so a note alone never
  # refuses a write: the fact keeps the note it had.
  defp same_qualifiers(%Fact{ref: ref} = fact, qualifiers) do
    given = Map.delete(qualifiers, "note")

    if given == %{} or given == Map.delete(fact.qualifiers || %{}, "note"),
      do: :ok,
      else: {:error, {:qualifiers_differ, ref}}
  end

  defp initial_review(actor, "note", %{"applies_to" => "protect:" <> _}) do
    if owner?(actor), do: :confirmed, else: :unreviewed
  end

  defp initial_review(_, _, _), do: :unreviewed

  defp assert_new(actor, attrs, link_kind, subject, object, sources, standing, opts) do
    disagree? = link_kind.cardinality == :one and standing != []

    fact =
      insert_fact!(
        %{
          subject_id: subject.id,
          predicate: link_kind.key,
          object: object,
          project_id: attrs[:project_id],
          qualifiers: attrs.qualifiers,
          review: initial_review(actor, link_kind.key, attrs.qualifiers),
          valid_from: usec(attrs[:valid_from]) || now(),
          status: if(disagree?, do: :conflict, else: :current)
        },
        opts
      )

    cite!(fact, sources ++ turn_source(actor, fact))

    if disagree? do
      for %Fact{status: :current} = other <- standing do
        other |> Ecto.Changeset.change(status: :conflict) |> Repo.update!()
      end

      # One conflict per standing value, so a value kept beside another
      # (Keep both) is never left reading conflict with no conflict open.
      conflicts =
        for other <- standing, do: open_conflict!(actor, other, fact, subject, link_kind)

      {:ok, %{fact: fact, outcome: :conflict, conflict: List.last(conflicts)}}
    else
      {:ok, %{fact: fact, outcome: :created, conflict: nil}}
    end
  end

  # `cards: false` leaves out the item, for a disagreement that came from a linked machine.
  defp open_conflict!(actor, a, b, subject, link_kind, opts \\ []) do
    conflict =
      Repo.insert!(%Conflict{
        fact_a_id: a.id,
        fact_b_id: b.id,
        project_id: b.project_id || a.project_id,
        status: :open
      })

    if Keyword.get(opts, :cards, true),
      do:
        Pending.open!(actor, %{
          kind: :conflict,
          summary:
            "#{subject.name} #{link_kind.label} #{text_of(a)} (#{a.ref}) or #{text_of(b)} (#{b.ref})?",
          refs: %{"conflict_id" => conflict.id, "fact_a_id" => a.id, "fact_b_id" => b.id},
          offers: ["keep_a", "keep_b", "keep_both"],
          project_id: conflict.project_id
        })

    conflict
  end

  # Keeps a slot's conflicts true to its facts, inside the write's change.
  # An open conflict naming a fact that no longer stands settles, with its
  # item. When the other fact still stands and the fact that replaced the
  # gone one stands too, those two now disagree, so one conflict opens
  # between them unless one already does. Then each standing fact reads
  # conflict exactly when an open conflict names it.
  defp settle_conflicts!(actor, change, subject_id, predicate, opts \\ []) do
    by_id = subject_id |> slot_facts(predicate) |> Map.new(&{&1.id, &1})

    Enum.each(open_conflicts(Map.keys(by_id)), fn conflict ->
      [a, b] = Enum.map(Conflict.fact_ids(conflict), &by_id[&1])

      unless Fact.standing?(a) and Fact.standing?(b) do
        close_conflict!(change, conflict, a, b, settled_receipt(a, b, by_id))
        handed_over!(actor, a, b, by_id, opts)
      end
    end)

    named =
      by_id
      |> Map.keys()
      |> open_conflicts()
      |> Enum.flat_map(&Conflict.fact_ids/1)
      |> MapSet.new()

    subject_id
    |> slot_facts(predicate)
    |> Enum.filter(&Fact.standing?/1)
    |> Enum.each(fn fact ->
      status = if MapSet.member?(named, fact.id), do: :conflict, else: :current

      if fact.status != status,
        do: fact |> Ecto.Changeset.change(status: status) |> Repo.update!()
    end)
  end

  # Every fact of one subject and predicate, retired ones included.
  defp slot_facts(subject_id, predicate),
    do: Repo.all(from f in Fact, where: f.subject_id == ^subject_id and f.predicate == ^predicate)

  defp open_conflicts([]), do: []

  defp open_conflicts(fact_ids) do
    Repo.all(
      from c in Conflict,
        where: c.status == :open and (c.fact_a_id in ^fact_ids or c.fact_b_id in ^fact_ids),
        order_by: [asc: c.inserted_at]
    )
  end

  defp close_conflict!(change, conflict, a, b, receipt) do
    resolution =
      cond do
        Fact.standing?(a) -> :kept_a
        Fact.standing?(b) -> :kept_b
        true -> nil
      end

    conflict
    |> Ecto.Changeset.change(status: :resolved, resolution: resolution)
    |> Repo.update!()

    for item <- Pending.open_for_conflict(conflict.id),
        do: Pending.settle!(change, item, receipt)
  end

  # The fact that replaced a gone conflict member takes the question over
  # from it when the other member still stands, unless the two were asked
  # about already: an open conflict names them, or the owner kept both.
  defp handed_over!(actor, a, b, by_id, opts) do
    with {gone, kept} <- gone_and_kept(a, b),
         %Fact{} = by <- by_id[gone.replaced_by_id],
         true <- Fact.standing?(by) and by.id != kept.id,
         false <- asked?(kept, by) do
      open_conflict!(
        actor,
        kept,
        by,
        Repo.get!(Node, kept.subject_id),
        Repo.get_by!(LinkKind, key: kept.predicate),
        opts
      )
    end
  end

  defp asked?(a, b) do
    Repo.exists?(
      from c in Conflict,
        where:
          ((c.fact_a_id == ^a.id and c.fact_b_id == ^b.id) or
             (c.fact_a_id == ^b.id and c.fact_b_id == ^a.id)) and
            (c.status == :open or c.resolution == :kept_both)
    )
  end

  @doc false
  # After facts of this subject and predicate came from a linked machine
  # (Ontic.Ontology.Sync): the conflicts that they answer close, and two values that stand
  # and that nobody kept side by side open one. It opens no item.
  def settle_synced!(actor, change, subject_id, predicate) do
    settle_conflicts!(actor, change, subject_id, predicate, cards: false)

    if Repo.get_by!(LinkKind, key: predicate).cardinality == :one,
      do:
        same_time_conflicts!(actor, change, standing_facts(subject_id, predicate), cards: false),
      else: 0
  end

  @doc """
  The backfill merge's same-time rule once it has ordered a single-valued
  (subject, predicate) by world time (`Ontic.Backfill.Merge`): the values
  that stand at the slot's latest time disagree, so one conflict and one
  item open for each two of `facts` that stand and that no open conflict
  names and the owner did not keep both of. The slot's conflicts are then
  settled, so each standing fact reads conflict exactly when an open
  conflict names it. Runs inside the caller's `change` and answers how many
  conflicts it opened.
  """
  @spec same_time_conflicts!(actor(), Ledger.Change.t(), [Fact.t()], keyword()) ::
          non_neg_integer()
  def same_time_conflicts!(actor, change, facts, opts \\ []) do
    standing = facts |> Enum.map(&Repo.get!(Fact, &1.id)) |> Enum.filter(&Fact.standing?/1)

    pairs =
      for {a, i} <- Enum.with_index(standing),
          b <- Enum.drop(standing, i + 1),
          not asked?(a, b),
          do: {a, b}

    case {standing, pairs} do
      {_standing, []} ->
        0

      {[first | _], pairs} ->
        subject = Repo.get!(Node, first.subject_id)
        link_kind = Repo.get_by!(LinkKind, key: first.predicate)
        Enum.each(pairs, fn {a, b} -> open_conflict!(actor, a, b, subject, link_kind, opts) end)
        settle_conflicts!(actor, change, first.subject_id, first.predicate, opts)
        length(pairs)
    end
  end

  defp gone_and_kept(a, b) do
    case {Fact.standing?(a), Fact.standing?(b)} do
      {false, true} -> {a, b}
      {true, false} -> {b, a}
      _ -> nil
    end
  end

  defp settled_receipt(a, b, by_id) do
    gone =
      for fact <- [a, b], not Fact.standing?(fact) do
        case fact do
          %Fact{retired_at: %DateTime{}} -> "#{fact.ref} was retired"
          %Fact{replaced_by_id: id} -> "#{fact.ref} was replaced by #{ref_of(by_id[id])}"
        end
      end

    "Settled: " <> Enum.join(gone, " and ") <> "."
  end

  defp ref_of(%Fact{ref: ref}), do: ref
  defp ref_of(nil), do: "a later value"

  # The owner's correction or Override answers the conflicts the old fact was
  # in: the values in `wins` stand and each other fact it disagreed with reads
  # replaced by the first of them.
  defp owner_wins!(change, old, [fact | _] = wins, receipt) do
    for conflict <- open_conflicts([old.id]) do
      [a, b] = Enum.map(Conflict.fact_ids(conflict), &Repo.get!(Fact, &1))
      other = if a.id == old.id, do: b, else: a

      if other.id not in Enum.map(wins, & &1.id) and Fact.standing?(other) do
        other
        |> Ecto.Changeset.change(
          status: :replaced,
          replaced_by_id: fact.id,
          end_reason: :conflict_lost
        )
        |> Repo.update!()
      end

      [a, b] = Enum.map([a, b], &Repo.get!(Fact, &1.id))
      close_conflict!(change, conflict, a, b, receipt)
    end
  end

  ## Replacing, correcting and reviewing

  @doc """
  Replaces a standing fact with a new value as `actor`. `new` takes the
  object (`object_id` or `value`), `valid_from` (default now), `sources`
  and `project_id`. `evidence` is a source spec (or a list of them) the new
  fact cites.

  The value whose world time is earlier ends up replaced by the other, with
  `valid_to` set to the later `valid_from`. Replacing a fact the owner
  confirmed or corrected needs evidence from anyone but them; without it
  nothing is written and the call answers `{:error, :evidence_required}`.
  With it, the new fact is marked changed by an agent and one
  `agent_changed` item offers Override.

  The outcome is `:replaced`, `:landed_replaced` (the new value is the
  older one), or `:merged` when a standing fact already holds the value and
  only gains the sources. An old fact with no `valid_from` counts as older.

  `fact_id` may be a list: standing facts of one subject and predicate, such
  as the values of a conflict, that a value later than each of them replaces
  together, in one change. Each reads replaced by the new fact, so the
  conflict they were in settles with no question handed over between them;
  a value older than any of them answers `{:error, :not_later}`. The result's
  `replaced` is the first of them.
  """
  @spec replace(
          actor(),
          String.t() | [String.t()],
          map(),
          source_spec() | [source_spec()] | nil,
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def replace(actor, fact_id, new, evidence, opts \\ []) do
    new = Map.new(new)
    evidence = List.wrap(evidence)

    with {:ok, [old | _] = olds} <- standing_slot(fact_id),
         :ok <- editable_predicate(old),
         {:ok, link_kind} <- approved_link_kind(old.predicate),
         {:ok, object} <- object(link_kind, new),
         {:ok, qualifiers} <- qualifiers(actor, new[:qualifiers]),
         :ok <- evidence_ok(actor, olds, evidence),
         {:ok, premises} <- premises(actor, new[:derived_from], opts) do
      sources = evidence ++ Map.get(new, :sources, [])

      texts =
        object
        |> object_texts()
        |> Map.merge(source_texts(sources))
        |> Map.merge(qualifier_texts(qualifiers))

      subject = Repo.get!(Node, old.subject_id)
      valid_from = usec(new[:valid_from]) || now()

      transact(
        actor,
        "Replaced #{Enum.map_join(olds, " and ", & &1.ref)} with #{describe(object)}",
        fn change ->
          lock_fact_slot!(old.subject_id, old.predicate)
          object = screened_object(object, change.texts)
          sources = screened_sources(sources, change.texts)
          new = Map.put(new, :qualifiers, screened_qualifiers(change.texts))

          olds = Enum.map(olds, &Repo.get!(Fact, &1.id))

          cond do
            not Enum.all?(olds, &Fact.standing?/1) ->
              {:error, :not_standing}

            match?([_, _ | _], olds) and not Enum.all?(olds, &not_before?(valid_from, &1)) ->
              {:error, :not_later}

            true ->
              at = {subject, link_kind, valid_from}

              actor
              |> replace_locked(change, olds, at, object, sources, new, opts)
              |> derived!(premises)
          end
        end,
        texts: texts
      )
    end
  end

  # The premises a write names, each a standing fact the caller can see.
  defp premises(_actor, nil, _opts), do: {:ok, []}

  defp premises(actor, refs, opts) when is_list(refs) do
    scope = scope(as: Keyword.get_lazy(opts, :as, fn -> premise_view(actor) end))

    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, premises} ->
      case fetch_fact(ref, scope) do
        {:ok, %Fact{} = premise} ->
          if Fact.standing?(premise),
            do: {:cont, {:ok, [premise | premises]}},
            else: {:halt, {:error, {:premise_not_standing, premise.ref}}}

        {:error, :unknown_fact} ->
          {:halt, {:error, {:unknown_premise, to_string(ref)}}}
      end
    end)
  end

  defp premises(_actor, other, _opts), do: {:error, {:unknown_premise, inspect(other)}}

  defp premise_view(actor), do: if(owner?(actor), do: :owner, else: {:agent, :work})

  # Records that the written fact rests on its premises, in the write's
  # change. A fact is never its own premise.
  defp derived!({:ok, %{fact: %Fact{id: id}}} = written, [_ | _] = premises) do
    insert_derivations!(id, Enum.map(premises, &{&1.id, nil}))
    written
  end

  defp derived!(result, _premises), do: result

  defp insert_derivations!(id, premises) do
    now = now()

    rows =
      for {premise_id, settled_at} <- Enum.uniq(premises), premise_id != id do
        %{
          id: Ecto.UUID.generate(version: 7),
          derived_fact_id: id,
          premise_fact_id: premise_id,
          settled_at: settled_at,
          inserted_at: now,
          updated_at: now
        }
      end

    # Touch live pairs so the ledger records the later merge's dependency.
    # Only a retired pair takes the incoming settlement on reactivation.
    reuse =
      from d in Derivation,
        update: [
          set: [
            retired_at: nil,
            settled_at:
              fragment(
                "CASE WHEN ? IS NULL THEN ? ELSE EXCLUDED.settled_at END",
                d.retired_at,
                d.settled_at
              ),
            updated_at: ^now
          ]
        ]

    ids = Enum.map(rows, & &1.premise_fact_id)

    for premise <- Repo.all(from f in Fact, where: f.id in ^ids),
        do: Ontic.Ontology.Impact.premise(id, premise)

    Repo.insert_all(Derivation, rows,
      on_conflict: reuse,
      conflict_target: [:derived_fact_id, :premise_fact_id]
    )
  end

  # The standing facts a replace names, one subject and predicate.
  defp editable_predicate(%Fact{predicate: "agreement"}), do: {:error, :reserved_agreement}
  defp editable_predicate(_), do: :ok

  defp standing_slot(fact_ids) do
    fact_ids
    |> List.wrap()
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn id, {:ok, olds} ->
      case standing_fact(id) do
        {:ok, old} -> {:cont, {:ok, [old | olds]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, []} ->
        {:error, :unknown_fact}

      {:ok, [old | _] = olds} ->
        if Enum.all?(olds, &(&1.subject_id == old.subject_id and &1.predicate == old.predicate)),
          do: {:ok, Enum.reverse(olds)},
          else: {:error, :not_one_slot}

      error ->
        error
    end
  end

  # A fact with no world time counts as older than any new value.
  defp not_before?(_valid_from, %Fact{valid_from: nil}), do: true
  defp not_before?(valid_from, fact), do: DateTime.compare(valid_from, fact.valid_from) != :lt

  defp replace_locked(
         actor,
         change,
         olds,
         {subject, link_kind, valid_from},
         object,
         sources,
         new,
         opts
       ) do
    [old | _] = olds
    key = object_key(object)
    later? = Enum.all?(olds, &not_before?(valid_from, &1))
    agent_changed? = later? and Enum.any?(olds, &protected?/1) and not owner?(actor)
    # An older value lands replaced by the earliest old value at or after
    # it, so its valid_to never falls before its valid_from.
    next = if not later?, do: next_old(olds, valid_from)

    equal =
      standing_facts(old.subject_id, old.predicate)
      |> Enum.find(&(&1.object_key == key))
      |> earlier_episode(later?, valid_from)

    write =
      case equal do
        %Fact{} = equal ->
          with :ok <- same_qualifiers(equal, new.qualifiers), do: {:ok, {equal, sources}}

        nil ->
          with :ok <- not_put_away(actor, opts, old.subject_id, old.predicate),
               :ok <- not_retracted(old.subject_id, old.predicate, key, sources) do
            fact =
              insert_fact!(
                %{
                  subject_id: old.subject_id,
                  predicate: old.predicate,
                  object: object,
                  project_id: new[:project_id] || old.project_id,
                  qualifiers: new.qualifiers,
                  valid_from: valid_from,
                  status: if(later?, do: :current, else: :replaced),
                  valid_to: if(later?, do: nil, else: next.valid_from),
                  replaced_by_id: if(later?, do: nil, else: next.id),
                  end_reason: if(later?, do: nil, else: :superseded),
                  agent_changed: agent_changed?
                },
                opts
              )

            {:ok, {fact, sources ++ turn_source(actor, fact)}}
          end
      end

    with {:ok, {fact, cite}} <- write do
      how = %{later?: later?, agent_changed?: agent_changed?, equal: equal}
      replaced_locked(actor, change, olds, {subject, link_kind, valid_from}, {fact, cite}, how)
    end
  end

  # The old value at or after `valid_from` that comes first; an old with no
  # world time counts as before any value.
  defp next_old(olds, valid_from) do
    olds
    |> Enum.filter(&(&1.valid_from && DateTime.compare(&1.valid_from, valid_from) != :lt))
    |> Enum.min_by(& &1.valid_from, DateTime)
  end

  # An older value equal to a standing one that starts later, with another
  # value's start between them, is an earlier episode of that value: it
  # lands as its own replaced row instead of adding sources to the later one.
  defp earlier_episode(%Fact{valid_from: %DateTime{} = from} = equal, false, valid_from) do
    if DateTime.compare(from, valid_from) == :gt and other_start_between?(equal, valid_from, from),
      do: nil,
      else: equal
  end

  defp earlier_episode(equal, _later?, _valid_from), do: equal

  defp other_start_between?(fact, from, to) do
    Repo.exists?(
      from f in Fact,
        where:
          f.subject_id == ^fact.subject_id and f.predicate == ^fact.predicate and
            f.object_key != ^fact.object_key and is_nil(f.retired_at) and
            f.valid_from > ^from and f.valid_from < ^to and
            (f.status != :replaced or f.end_reason == :superseded or
               (is_nil(f.end_reason) and not is_nil(f.valid_to)))
    )
  end

  defp replaced_locked(actor, change, olds, {subject, link_kind, valid_from}, {fact, cite}, how) do
    %{later?: later?, agent_changed?: agent_changed?, equal: equal} = how
    [old | _] = olds
    cite!(fact, cite)

    for old <- olds, later? and fact.id != old.id do
      old
      |> Ecto.Changeset.change(
        status: :replaced,
        valid_to: valid_from,
        replaced_by_id: fact.id,
        end_reason: :superseded
      )
      |> Repo.update!()
    end

    for old <- olds, agent_changed? and protected?(old) and fact.id != old.id do
      Pending.open!(actor, %{
        kind: :agent_changed,
        summary:
          "#{Pending.who(actor)} changed a fact you confirmed. " <>
            "Was: #{subject.name} #{link_kind.label} #{text_of(old)}. " <>
            "Now: #{subject.name} #{link_kind.label} #{text_of(fact)} (#{fact.ref}).",
        refs: %{"fact_id" => fact.id, "previous_fact_id" => old.id},
        offers: ["confirm", "override"],
        project_id: fact.project_id
      })
    end

    # A value some standing fact already holds only adds sources, unless
    # it is a later value another fact holds, which replaces the old ones.
    outcome =
      cond do
        equal != nil and (equal.id in Enum.map(olds, & &1.id) or not later?) -> :merged
        later? -> :replaced
        true -> :landed_replaced
      end

    settle_conflicts!(actor, change, old.subject_id, old.predicate)
    {:ok, %{fact: Repo.get!(Fact, fact.id), replaced: Repo.get!(Fact, old.id), outcome: outcome}}
  end

  # New source kinds never grant agents replacement authority by default.
  @stored_evidence_kinds ~w(slack_message slack_thread jira_issue jira_comment bw_ticket upload artifact archive_turn)a
  @inline_evidence_kinds ~w(slack_message slack_thread jira_issue jira_comment bw_ticket upload artifact)a

  @doc false
  # Whether `evidence` satisfies the confirmed-fact replacement rule for
  # `actor` replacing `olds`. Called by `Ontic.Tools.Ontology` ahead of
  # writing a new object node so a refused replace leaves no orphan node.
  @spec evidence_ok?(actor(), [Fact.t()], source_spec() | [source_spec()] | nil) :: boolean()
  def evidence_ok?(actor, olds, evidence) do
    evidence_ok(actor, List.wrap(olds), List.wrap(evidence)) == :ok
  end

  defp evidence_ok(actor, olds, evidence) do
    protected = Enum.filter(olds, &protected?/1)

    cond do
      protected == [] or owner?(actor) -> :ok
      agent?(actor) and new_evidence?(evidence, protected) -> :ok
      not agent?(actor) and evidence != [] -> :ok
      true -> {:error, :evidence_required}
    end
  end

  defp agent?({:agent, _agent, _session, _turn}), do: true
  defp agent?({:remote_agent, _peer, _agent, _session, _domain}), do: true
  defp agent?(_actor), do: false

  defp new_evidence?(evidence, protected) do
    protected_ids = Enum.map(protected, & &1.id)
    stored_evidence?(evidence, protected_ids) or external_evidence?(evidence, protected_ids)
  end

  defp stored_evidence?(evidence, protected_ids) do
    ids =
      for spec <- evidence,
          id = Map.new(spec)[:source_id],
          {:ok, id} <- [cast_id(id)],
          do: id

    ids != [] and
      Repo.exists?(
        from s in Source,
          as: :source,
          where: s.id in ^ids and s.kind in ^@stored_evidence_kinds,
          where:
            not exists(
              from fs in FactSource,
                where: fs.source_id == parent_as(:source).id and fs.fact_id in ^protected_ids
            )
      )
  end

  defp external_evidence?(evidence, protected_ids) do
    candidates =
      for spec <- evidence,
          map = Map.new(spec),
          is_nil(map[:source_id]),
          kind = parse_source_kind(map[:kind]),
          kind in @inline_evidence_kinds,
          locator = map[:locator],
          valid_evidence_locator?(locator) do
        {kind, Source.locator_key(locator)}
      end

    if candidates == [] do
      false
    else
      cited =
        Repo.all(
          from fs in FactSource,
            join: s in Source,
            on: s.id == fs.source_id,
            where: fs.fact_id in ^protected_ids,
            select: {s.kind, s.locator_key}
        )
        |> MapSet.new()

      Enum.any?(candidates, &(not MapSet.member?(cited, &1)))
    end
  end

  defp parse_source_kind(kind) when is_atom(kind) and not is_nil(kind) do
    if kind in Source.kinds(), do: kind
  end

  defp parse_source_kind(kind) when is_binary(kind) do
    Enum.find(Source.kinds(), &(Atom.to_string(&1) == kind))
  end

  defp parse_source_kind(_other), do: nil

  defp valid_evidence_locator?(locator) when is_map(locator) and map_size(locator) > 0 do
    Enum.all?(locator, fn {_k, v} ->
      (is_binary(v) and String.trim(v) != "") or is_number(v)
    end)
  end

  defp valid_evidence_locator?(_other), do: false

  defp protected?(%Fact{review: review}), do: review in [:confirmed, :corrected]

  @doc "Accept a Scribe proposal as a new confirmed project note in the change that settles its item."
  def accept_proposal(actor, proposal_id, item_id) do
    with :ok <- owner_only(actor),
         {:ok, project, item, source, value} <- Ontic.Scribe.revalidate(proposal_id, item_id) do
      transact(actor, "Accepted a project note", fn change ->
        with :ok <- Ontic.Scribe.lock_review(project, item),
             {:ok, link} <- approved_link_kind("note"),
             {:ok, subject} <- standing_node(project.node_id),
             :ok <- check_kinds(link, subject.kind_key, nil) do
          lock_fact_slot!(subject.id, link.key)
          object = {:value, value}
          key = object_key(object)

          with :ok <- not_retracted(subject.id, link.key, key, [source]),
               false <- Enum.any?(standing_facts(subject.id, link.key), &(&1.object_key == key)) do
            fact =
              insert_fact!(%{
                subject_id: subject.id,
                predicate: link.key,
                object: object,
                project_id: project.id,
                valid_from: source.observed_at,
                status: :current,
                review: :confirmed
              })

            cite!(fact, [source], proposal_id)
            Pending.settle!(change, item, "Added a project note.")
            {:ok, fact}
          else
            true -> {:error, :already_recorded}
            error -> error
          end
        end
      end)
    end
  end

  @doc """
  The owner's correction: a new confirmed fact holding `new` (`object_id` or
  `value`), with `corrected_from_id` naming the old fact, and the old fact
  retired with review corrected, in one change by the owner. The new fact cites
  one manual source, their correction, and never the old fact's sources,
  which said the value they corrected away. When a standing fact already
  holds the new value, it is confirmed and cites the manual source.
  """
  @spec correct(actor(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def correct(actor, fact_id, new) do
    new = Map.new(new)

    with :ok <- owner_only(actor),
         {:ok, old} <- live_fact(fact_id),
         :ok <- editable_predicate(old),
         {:ok, link_kind} <- link_kind(old.predicate),
         {:ok, object} <- object(link_kind, new) do
      transact(actor, "Corrected #{old.ref} to #{describe(object)}", fn change ->
        lock_fact_slot!(old.subject_id, old.predicate)

        # Read again under the lock: a writer that held it may have retired
        # or replaced the row since.
        with {:ok, old} <- live_fact(old.id) do
          correct_locked(change, old, object)
        end
      end)
    end
  end

  @doc "Change or retire the exact decision revision the owner saw."
  def revise_agreement(actor, %Fact{predicate: "agreement"} = seen, value) do
    with :ok <- owner_only(actor),
         :ok <- if(value == :retire, do: :ok, else: screen_agreement([value])) do
      transact(actor, "Revised decision #{seen.ref}", fn change ->
        lock_decisions!(seen.project_id)
        lock_fact_slot!(seen.subject_id, "agreement")

        case standing_facts(seen.subject_id, "agreement") do
          [old] when old.id == seen.id and old.updated_at == seen.updated_at ->
            Ontic.Ontology.Impact.changing(old.project_id, change.id, fn ->
              revise_locked(old, value)
            end)

          _ ->
            {:error, :decision_changed}
        end
      end)
    end
  end

  defp revise_locked(old, :retire) do
    retired =
      old |> Ecto.Changeset.change(retired_at: now(), end_reason: :retracted) |> Repo.update!()

    {:ok, %{fact: retired}}
  end

  defp revise_locked(%{value: text}, text), do: {:error, :decision_changed}

  defp revise_locked(old, text) do
    at = now()
    ended = end_agreement(old, at)

    fact =
      insert_fact!(%{
        subject_id: old.subject_id,
        predicate: "agreement",
        object: {:value, text},
        project_id: old.project_id,
        qualifiers: %{"role" => "owner"},
        valid_from: at,
        status: :current,
        review: :confirmed
      })

    ended = link_successor(ended, fact)

    cite!(fact, [%{kind: :manual, locator: %{"revision_of" => old.ref}, excerpt: text}])
    {:ok, %{fact: fact, corrected: ended}}
  end

  defp correct_locked(change, old, object) do
    old =
      old
      |> Ecto.Changeset.change(retired_at: now(), review: :corrected)
      |> Repo.update!()

    key = object_key(object)

    fact =
      case Enum.find(standing_facts(old.subject_id, old.predicate), &(&1.object_key == key)) do
        # Forced, so change_rows records the fact this correction landed on
        # even when it was already confirmed.
        %Fact{} = equal ->
          equal
          |> Ecto.Changeset.change(
            review: :confirmed,
            corrected_from_id: equal.corrected_from_id || old.id
          )
          |> Repo.update!(force: true)

        nil ->
          insert_fact!(%{
            subject_id: old.subject_id,
            predicate: old.predicate,
            object: object,
            project_id: old.project_id,
            qualifiers: old.qualifiers,
            valid_from: old.valid_from,
            valid_to: old.valid_to,
            replaced_by_id: old.replaced_by_id,
            end_reason: old.end_reason,
            corrected_from_id: old.id,
            status: if(old.status == :replaced, do: :replaced, else: :current),
            review: :confirmed
          })
      end

    cite!(fact, [correction_source(old)])

    receipt = "Corrected to #{text_of(fact)} (#{fact.ref})."

    for item <- Pending.open_agent_changed_for_facts([old.id]),
        do: Pending.settle!(change, item, receipt)

    owner_wins!(change, old, [fact], receipt)
    settle_conflicts!(:owner, change, old.subject_id, old.predicate)
    {:ok, %{fact: Repo.get!(Fact, fact.id), corrected: old}}
  end

  # The owner's word for a corrected value: one manual source per correction.
  defp correction_source(%Fact{} = old) do
    %{
      kind: :manual,
      locator: %{"correction_of" => old.ref},
      title: "Your correction",
      observed_at: now()
    }
  end

  @doc """
  The owner confirms a fact. A fact an agent changed settles its
  `agent_changed` item, and a fact that needs review because a premise
  stopped standing settles those derivations (`settled_at`), so it reads
  reviewed until another premise changes. Undo puts them back. One that ended or
  changed on a linked machine stays as it is here, and is so there again
  (`as_there/2`).
  """
  @spec confirm(actor(), String.t()) :: {:ok, Fact.t()} | {:error, term()}
  def confirm(actor, fact_id) do
    with :ok <- owner_only(actor), {:ok, fact} <- live_fact(fact_id) do
      transact(actor, "Confirmed #{fact.ref}", fn change ->
        if fact.predicate == "agreement" or
             match?(%{"applies_to" => "protect:" <> _}, fact.qualifiers),
           do: lock_confirmations!([fact.id])

        # Forced, so change_rows records the fact even when it was already
        # confirmed: Undo and the change notice find this change by its row.
        fact =
          fact |> Ecto.Changeset.change(review: :confirmed) |> Repo.update!(force: true)

        settle_derivations!([fact.id], now())
        Said.keep!([fact.id])

        for item <- Pending.open_agent_changed_for_facts([fact.id]),
            do: Pending.settle!(change, item, "Confirmed #{fact.ref}.")

        {:ok, fact}
      end)
    end
  end

  @doc """
  The owner confirms every non-agreement fact of `fact_ids` in one change, as the filtered
  review list's "Confirm these N" (ontic.web.project.req.confirm), settling
  each one's `agent_changed` item. Every id must name a live fact, or
  nothing is written. Returns `{:ok, %{change_id:, facts:}}`.
  """
  @spec confirm_all(actor(), [String.t()]) :: {:ok, map()} | {:error, term()}
  def confirm_all(actor, fact_ids) do
    with :ok <- owner_only(actor), {:ok, ids} <- confirmation_ids(fact_ids) do
      confirm_batch(actor, "Confirmed #{length(ids)} facts", fn now ->
        query = live_confirmation_facts(ids)
        lock_confirmations!(ids)

        facts =
          Repo.all(from f in query, order_by: [asc: f.ref], lock: "FOR UPDATE")
          |> Map.new(&{&1.id, &1})

        if map_size(facts) == length(Enum.uniq(ids)) do
          ids = Enum.reject(ids, &(facts[&1].predicate == "agreement"))

          if ids == [] do
            {:error, :no_facts}
          else
            {_count, updated} =
              query
              |> where([f], f.predicate != "agreement")
              |> where([f], f.review != :confirmed)
              |> select([f], f)
              |> Repo.update_all(set: [review: :confirmed, updated_at: now])

            facts = Map.merge(facts, Map.new(updated, &{&1.id, &1}))
            {:ok, Enum.map(ids, &Map.fetch!(facts, &1))}
          end
        else
          {:error, :unknown_fact}
        end
      end)
    end
  end

  @doc """
  Confirms the shown fact IDs that still belong to the project's unreviewed
  list and cite the given source, when filtered by source. Returns the IDs and
  refs updated in one Ledger change, or `{:error, :no_facts}` if none qualify.
  """
  @spec confirm_unreviewed(actor(), [String.t()], Project.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def confirm_unreviewed(actor, fact_ids, %Project{id: project_id} = project, source) do
    with :ok <- owner_only(actor), {:ok, ids} <- confirmation_ids(fact_ids) do
      node_ids = Ontic.Projects.node_ids(project)

      query =
        from f in live_confirmation_facts(ids),
          where:
            f.project_id == ^project_id or f.subject_id in ^node_ids or
              f.object_node_id in ^node_ids,
          where: f.predicate != "agreement",
          where:
            f.review == :unreviewed and not f.agent_changed and
              f.status not in [:conflict, :replaced],
          select: %{id: f.id, ref: f.ref}

      query = confirmation_source(query, source)

      confirm_batch(actor, "Confirmed unreviewed facts", fn now ->
        # Keep ordinary review batches to one UPDATE. If a protection is
        # present, leave the whole batch untouched until we hold its locks.
        protected = policy_facts(ids) |> select([f], f.id)
        ordinary = where(query, not exists(subquery(protected)))
        updates = [set: [review: :confirmed, updated_at: now]]

        result =
          case Repo.update_all(ordinary, updates) do
            {0, []} ->
              lock_confirmations!(ids)
              Repo.update_all(query, updates)

            updated ->
              updated
          end

        case result do
          {0, []} ->
            {:error, :no_facts}

          {_count, confirmed} ->
            by_id = Map.new(confirmed, &{&1.id, &1})
            {:ok, for(id <- Enum.uniq(ids), Map.has_key?(by_id, id), do: Map.fetch!(by_id, id))}
        end
      end)
    end
  end

  defp policy_facts(ids) do
    from f in Fact,
      where: f.id in ^ids,
      where:
        f.predicate == "agreement" or
          (f.predicate == "note" and
             starts_with(fragment("?->>'applies_to'", f.qualifiers), "protect:"))
  end

  defp lock_confirmations!(ids) do
    Repo.all(
      from f in policy_facts(ids),
        join: n in Node,
        on: n.id == f.subject_id,
        where: n.kind_key == "decision",
        distinct: true,
        select: coalesce(f.project_id, n.project_id)
    )
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
    |> Enum.each(&Repo.advisory_lock!(decision_key(&1)))
  end

  defp confirmation_source(query, nil), do: query

  defp confirmation_source(query, source) do
    case cast_id(source) do
      {:ok, id} ->
        where(
          query,
          [f],
          fragment(
            "EXISTS (SELECT 1 FROM fact_sources fs WHERE fs.fact_id = ? AND fs.source_id = ?)",
            f.id,
            type(^id, Ecto.UUID)
          )
        )

      :error ->
        where(query, false)
    end
  end

  defp live_confirmation_facts(ids),
    do: from(f in Fact, where: f.id in ^ids and is_nil(f.retired_at))

  defp confirmation_ids([]), do: {:error, :no_facts}

  defp confirmation_ids(ids) do
    ids
    |> Enum.reduce_while([], fn id, acc ->
      case cast_id(id) do
        {:ok, id} -> {:cont, [id | acc]}
        :error -> {:halt, {:error, :unknown_fact}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      reversed -> {:ok, Enum.reverse(reversed)}
    end
  end

  defp confirm_batch(actor, reason, update) do
    case Ledger.transact(actor, reason, fn change ->
           now = DateTime.utc_now()

           with {:ok, facts} <- update.(now) do
             Said.keep!(Enum.map(facts, & &1.id))
             Pending.settle_confirmed_facts!(change, Enum.map(facts, & &1.id), now)
             {:ok, facts}
           end
         end) do
      {:ok, {change, facts}} -> {:ok, %{change_id: change.id, facts: facts}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The owner lets a fact end or change here as it did on a linked machine. It waited for that, since
  they confirmed it here (`Ontic.Ontology.Sync.Said`). Confirm keeps it instead.
  """
  @spec as_there(actor(), String.t()) :: :ok | {:error, term()}
  def as_there(actor, fact_id) do
    with :ok <- owner_only(actor),
         {:ok, %Fact{id: id} = fact} <- standing_fact(fact_id),
         %{^id => %{what: what, machine: machine}} when what != "replaces" <- Said.there([id]),
         %Project{} = project <- Repo.get(Project, fact.project_id) do
      Sync.let_in(actor, project, [id], "Took over that #{fact.ref} #{what} on #{machine}")
    else
      {:error, _reason} = error -> error
      _nothing_waits -> {:error, :changed_since}
    end
  end

  # Confirm settles the unsettled derivations of `fact_ids` whose premise no
  # longer stands. An UPDATE, never a DELETE: the table is audited.
  defp settle_derivations!(fact_ids, at) do
    Repo.update_all(Derivation.unsettled_changed(fact_ids),
      set: [settled_at: at, updated_at: at]
    )
  end

  # What undo/2 puts back on a row its change updated.
  @restorable %{
    "facts" =>
      {Fact,
       [
         :status,
         :review,
         :retired_at,
         :valid_from,
         :valid_to,
         :qualifiers,
         :replaced_by_id,
         :agent_changed,
         :end_reason,
         :corrected_from_id
       ]},
    "nodes" => {Node, [:retired_at, :aliases, :alias_keys, :merged_into_id]},
    "pending_items" => {Pending.Item, [:status, :settled_change_id, :settled_at, :receipt]},
    "conflicts" => {Conflict, [:status, :resolution]},
    "kinds" => {Kind, [:status]},
    "link_kinds" => {LinkKind, [:status]},
    "fact_derivations" => {Derivation, [:settled_at, :retired_at]}
  }

  # What unmerge/2 puts back: what Undo does, and the project and account
  # rows a merge pointed at its survivor.
  @unmerge_restorable Map.merge(@restorable, %{
                        "projects" => {Project, [:node_id, :repo_node_id]},
                        "accounts" => {Ontic.People.Account, [:node_id]}
                      })

  @doc """
  The owner's Undo on one of their fact changes (ontic.web.project.req.fact_undo):
  one change, naming the undone one in `undoes_change_id`, that puts each
  fact, pending item and conflict the change updated back to its values
  before it, retires each fact it inserted and closes each conflict it
  opened, with its item. Undo on their approval of a
  kind or link kind (ontic.ontology.req.kind_approval_undo) puts it back to
  proposed and reopens its proposal item, while no standing node uses the
  kind and no standing fact the link kind. A change that wrote no facts row
  and approved nothing answers `{:error, :nothing_to_undo}`, and one that a
  later change built on (one of its rows written again since, a fact it
  inserted cited since, or a node or fact using what it approved)
  `{:error, :changed_since}`; both write nothing. A node merge answers
  `{:error, :merge_change}`: `unmerge/2` reverses it. Undo on `put_away/3`
  brings its facts back (`Ontic.Ontology.PutAway.undo/2`).
  """
  @spec undo(actor(), String.t()) :: {:ok, Ledger.Change.t()} | {:error, term()}
  def undo(actor, change_id) do
    with :ok <- owner_only(actor),
         {:ok, id} <- Ecto.UUID.cast(change_id),
         %Ledger.Change{} = undone <- Repo.get(Ledger.Change, id) || {:error, :not_found} do
      if PutAway.change?(undone),
        do: PutAway.undo(actor, undone),
        else: undo_change(actor, undone)
    else
      :error -> {:error, :not_found}
      error -> error
    end
  end

  defp undo_change(actor, %Ledger.Change{id: id} = undone) do
    with :ok <- if(node_merge?(undone), do: {:error, :merge_change}, else: :ok),
         rows = undo_rows(id, @restorable),
         :ok <- undoable(id, rows) do
      transact(
        actor,
        "Undid: #{undone.reason}",
        fn change ->
          project_id =
            Enum.find_value(slots(rows), fn
              {subject, "agreement"} -> Repo.get!(Node, subject).project_id
              _ -> nil
            end)

          lock_decisions!(project_id)

          for {subject_id, "agreement"} <- slots(rows) do
            lock_fact_slot!(subject_id, "agreement")
            ids = for %{table: "facts", row_id: id} <- rows, do: id

            if unchanged_since(id, rows) != :ok or
                 Enum.any?(standing_facts(subject_id, "agreement"), &(&1.id not in ids)),
               do: Repo.rollback(:changed_since)
          end

          Ontic.Ontology.Impact.changing(project_id, change.id, fn ->
            revert_rows!(change, rows, @restorable)

            for {subject_id, predicate} <- slots(rows),
                do: settle_conflicts!(actor, change, subject_id, predicate)

            {:ok, undone}
          end)
        end,
        undoes_change_id: id
      )
    end
  end

  # Newest first, so a row the change wrote twice ends at its oldest
  # values. Rows stamped in one microsecond keep one order between reads,
  # by table and row, and a row's UPDATE comes before its INSERT, since an
  # update always follows the insert: an inserted fact is retired after its
  # update is reverted, never un-retired by it.
  defp undo_rows(id, restorable) do
    Repo.all(
      from r in "change_rows",
        where: r.change_id == type(^id, Ecto.UUID) and r.table_name in ^Map.keys(restorable),
        order_by: [desc: r.at, asc: r.table_name, asc: r.row_id, desc: r.op],
        select: %{
          table: r.table_name,
          row_id: r.row_id,
          op: r.op,
          old: type(r.old, :map),
          at: r.at
        }
    )
  end

  defp undoable(id, rows) do
    cond do
      Enum.any?(rows, &(&1.table == "facts")) -> unchanged_since(id, rows)
      approvals(rows) != [] -> with :ok <- unused(approvals(rows)), do: unchanged_since(id, rows)
      true -> {:error, :nothing_to_undo}
    end
  end

  # The kinds and link kinds a change approved.
  defp approvals(rows) do
    for %{table: table, op: "UPDATE", row_id: id, old: %{"status" => "proposed"}} <- rows,
        table in ["kinds", "link_kinds"],
        do: {table, id}
  end

  # A kind a standing node uses, or a link kind a standing fact uses, is
  # built on, so its approval stays.
  defp unused(approvals) do
    used? =
      Enum.any?(approvals, fn
        {"kinds", id} ->
          key = Repo.get!(Kind, id).key
          Repo.exists?(from n in Node, where: n.kind_key == ^key and is_nil(n.retired_at))

        {"link_kinds", id} ->
          key = Repo.get!(LinkKind, id).key
          Repo.exists?(from f in Fact, where: f.predicate == ^key and is_nil(f.retired_at))
      end)

    if used?, do: {:error, :changed_since}, else: :ok
  end

  # The (subject, predicate) slots of the facts a change wrote.
  defp slots(rows) do
    ids = for %{table: "facts", row_id: id} <- rows, uniq: true, do: id

    Repo.all(
      from f in Fact,
        where: f.id in ^ids,
        distinct: true,
        select: {f.subject_id, f.predicate}
    )
  end

  # A later change built on this one when it wrote one of its rows again,
  # or cited a fact this one inserted: undoing would take that change's
  # work back too.
  defp unchanged_since(id, rows) do
    later? =
      Enum.any?(rows, fn row ->
        Repo.exists?(
          from r in "change_rows",
            where:
              r.table_name == ^row.table and r.row_id == ^row.row_id and r.at > ^row.at and
                r.change_id != type(^id, Ecto.UUID)
        ) or cited_since?(id, row)
      end)

    if later?, do: {:error, :changed_since}, else: :ok
  end

  defp cited_since?(id, %{table: "facts", op: "INSERT", row_id: fact_id, at: at}) do
    Repo.exists?(
      from fs in FactSource,
        join: r in "change_rows",
        on: r.table_name == "fact_sources" and r.row_id == type(fs.id, :string),
        where: fs.fact_id == ^fact_id and r.at > ^at and r.change_id != type(^id, Ecto.UUID)
    )
  end

  defp cited_since?(_id, _row), do: false

  # The conflicts the change opened close last, so no row put back after
  # them opens one again.
  defp revert_rows!(change, rows, restorable) do
    for {subject, "note"} <- slots(rows), do: lock_notes!(subject)

    rows
    |> Enum.sort_by(&match?(%{table: "conflicts", op: "INSERT"}, &1))
    |> Enum.each(&revert!(change, &1, restorable))
  end

  defp revert!(_change, %{table: "facts", op: "INSERT", row_id: id}, _restorable) do
    case Repo.get!(Fact, id) do
      %Fact{retired_at: nil} = fact ->
        fact |> Ecto.Changeset.change(retired_at: now()) |> Repo.update!()

      fact ->
        fact
    end
  end

  # A conflict the undone change opened asked its question for that change,
  # so it closes with its item.
  defp revert!(change, %{table: "conflicts", op: "INSERT", row_id: id}, _restorable) do
    case Repo.get!(Conflict, id) do
      %Conflict{status: :open} = conflict ->
        conflict |> Ecto.Changeset.change(status: :resolved) |> Repo.update!()

        for item <- Pending.open_for_conflict(id),
            do: Pending.settle!(change, item, "Undone.")

      _conflict ->
        :ok
    end
  end

  defp revert!(
         _change,
         %{table: "fact_derivations", op: "INSERT", row_id: id},
         @unmerge_restorable
       ) do
    Repo.get!(Derivation, id) |> Ecto.Changeset.change(retired_at: now()) |> Repo.update!()
  end

  defp revert!(_change, %{op: "INSERT"}, _restorable), do: :ok

  defp revert!(_change, %{table: table, op: "UPDATE", row_id: id, old: old}, restorable) do
    {schema, fields} = Map.fetch!(restorable, table)

    values =
      for field <- fields, Map.has_key?(old, to_string(field)), into: %{} do
        {:ok, value} = Ecto.Type.cast(schema.__schema__(:type, field), old[to_string(field)])
        {field, value}
      end

    case Repo.get!(schema, id) do
      %Fact{} = fact -> restand!(fact, values)
      row -> row |> Ecto.Changeset.change(values) |> Repo.update!()
    end
  end

  @doc """
  The owner's Override on a standing fact an agent changed: their earlier values
  are current again, and the agent's fact reads replaced with review
  overridden. Settles the fact's open `agent_changed` items. The earlier
  values are the facts those items name as `previous_fact_id`, one item per
  confirmed value the agent's change replaced, so Override from any of them
  puts every one back. Returns the first value kept. A fact that is no longer
  standing answers `{:error, :not_standing}`. Override answers the conflicts
  the fact is in too: the fact it disagreed with reads replaced by the value
  kept. One no agent changed, one the owner has since confirmed or corrected, or one with no
  open `agent_changed` item, `{:error, :nothing_to_override}`. When another
  standing fact already holds the earlier value, that fact is the one kept.
  """
  @spec override(actor(), String.t()) :: {:ok, Fact.t()} | {:error, term()}
  def override(actor, fact_id) do
    with :ok <- owner_only(actor), {:ok, fact} <- override_target(fact_id) do
      transact(actor, "Overrode #{fact.ref}", fn change ->
        lock_fact_slot!(fact.subject_id, fact.predicate)

        with {:ok, fact} <- override_target(fact.id),
             {:ok, previous} <- overridden_values(fact) do
          [kept | _] = all_kept = previous |> Enum.map(&keep!(fact, &1)) |> Enum.uniq_by(& &1.id)

          fact
          |> Ecto.Changeset.change(
            status: :replaced,
            review: :overridden,
            replaced_by_id: kept.id,
            valid_to: fact.valid_from,
            end_reason: :overridden
          )
          |> Repo.update!()

          receipt =
            "Overridden: #{Enum.map_join(all_kept, " and ", &text_of/1)} " <>
              if(match?([_], all_kept), do: "is", else: "are") <> " current again."

          for item <- Pending.open_agent_changed_for_facts([fact.id]),
              do: Pending.settle!(change, item, receipt)

          owner_wins!(change, fact, all_kept, receipt)
          settle_conflicts!(:owner, change, fact.subject_id, fact.predicate)
          {:ok, Repo.get!(Fact, kept.id)}
        end
      end)
    end
  end

  # The owner's earlier value back: the standing fact that already holds it,
  # or the earlier fact itself, current again.
  defp keep!(fact, previous) do
    Enum.find(
      standing_facts(fact.subject_id, fact.predicate),
      &(&1.id != fact.id and &1.object_key == previous.object_key)
    ) ||
      restand!(previous, status: :current, valid_to: nil, replaced_by_id: nil, end_reason: nil)
  end

  # Correcting retires the agent's fact, so a fact the owner corrected reads as
  # nothing to override, not as an unknown fact.
  defp override_target(id) do
    case standing_fact(id) do
      {:error, :unknown_fact} = error ->
        if corrected?(id), do: {:error, :nothing_to_override}, else: error

      found ->
        found
    end
  end

  defp corrected?(id) do
    case cast_id(id) do
      {:ok, id} -> match?(%Fact{review: :corrected}, Repo.get(Fact, id))
      :error -> false
    end
  end

  # The facts an agent's change replaced, as its open agent_changed items
  # name them, one per confirmed value it replaced: still readable, still
  # replaced, and never one the owner already overrode, so a second Override
  # cannot bring the agent's value back. The agent's fact is still
  # unreviewed: once the owner confirms or corrects it, its items are settled
  # and there is nothing to override.
  defp overridden_values(%Fact{agent_changed: true, review: :unreviewed} = fact) do
    previous =
      for item <- Pending.open_agent_changed_for_facts([fact.id]),
          id when is_binary(id) <- [item.refs["previous_fact_id"]],
          %Fact{status: :replaced, retired_at: nil} = previous <- [Repo.get(Fact, id)],
          previous.review != :overridden,
          uniq: true,
          do: previous

    if previous == [], do: {:error, :nothing_to_override}, else: {:ok, previous}
  end

  defp overridden_values(_fact), do: {:error, :nothing_to_override}

  @doc """
  The owner resolves a conflict, keeping `:a`, `:b` or `:both`. A fact not
  kept reads replaced by the one kept. Settles the conflict's item.
  """
  @spec resolve_conflict(actor(), String.t(), :a | :b | :both) ::
          {:ok, Conflict.t()} | {:error, term()}
  def resolve_conflict(actor, conflict_id, keep) when keep in [:a, :b, :both] do
    with :ok <- owner_only(actor),
         %Conflict{status: :open} = conflict <-
           Repo.get(Conflict, conflict_id) || {:error, :not_found} do
      [a, b] = Enum.map(Conflict.fact_ids(conflict), &Repo.get!(Fact, &1))

      transact(actor, "Resolved the conflict between #{a.ref} and #{b.ref}", fn change ->
        lock_fact_slot!(a.subject_id, a.predicate)

        # Read the conflict and its facts again under the lock.
        case Repo.get!(Conflict, conflict.id) do
          %Conflict{status: :open} = conflict ->
            [a, b] = Enum.map(Conflict.fact_ids(conflict), &Repo.get!(Fact, &1))
            resolve_locked(change, conflict, keep, a, b)

          %Conflict{} ->
            {:error, :resolved}
        end
      end)
    else
      %Conflict{} -> {:error, :resolved}
      error -> error
    end
  end

  defp resolve_locked(change, conflict, keep, a, b) do
    case keep do
      :both ->
        Enum.each([a, b], &stand!/1)

      :a ->
        loses!(b, a)
        stand!(a)

      :b ->
        loses!(a, b)
        stand!(b)
    end

    # One that ended or changed on a linked machine goes on when the owner keeps it here.
    Said.keep!([a.id, b.id])

    conflict =
      conflict
      |> Ecto.Changeset.change(status: :resolved, resolution: :"kept_#{keep}")
      |> Repo.update!()

    for item <- Pending.open_for_conflict(conflict.id),
        do: Pending.settle!(change, item, resolution_receipt(keep, a, b))

    settle_conflicts!(:owner, change, a.subject_id, a.predicate)
    {:ok, conflict}
  end

  defp stand!(%Fact{retired_at: nil, status: :conflict} = fact),
    do: fact |> Ecto.Changeset.change(status: :current) |> Repo.update!()

  defp stand!(fact), do: fact

  defp loses!(%Fact{retired_at: nil} = loser, winner),
    do:
      loser
      |> Ecto.Changeset.change(
        status: :replaced,
        replaced_by_id: winner.id,
        end_reason: :conflict_lost
      )
      |> Repo.update!()

  defp loses!(loser, _winner), do: loser

  @doc """
  The owner's Combine on a conflict (ontic.ontology.req.combine_conflict): one
  confirmed fact for the conflict's subject and predicate holding `text`,
  citing every source either side cites, each once, at the later world time
  of the two. Both sides read replaced by it, and the conflict resolves
  combined with its item settled, in one change that Undo reverts. When a
  standing fact of the slot already holds `text`, that fact is kept,
  confirmed, and gains the sources. A conflict no longer open answers
  `{:error, :resolved}`, and blank text `{:error, :blank}`.
  """
  @spec combine(actor(), String.t(), String.t()) ::
          {:ok, %{fact: Fact.t(), conflict: Conflict.t()}} | {:error, term()}
  def combine(actor, conflict_id, text) do
    text = String.trim(text || "")

    with :ok <- owner_only(actor),
         :ok <- if(text == "", do: {:error, :blank}, else: :ok),
         %Conflict{status: :open} = conflict <-
           Repo.get(Conflict, conflict_id) || {:error, :not_found},
         [a, b] = Enum.map(Conflict.fact_ids(conflict), &Repo.get!(Fact, &1)),
         {:ok, link_kind} <- link_kind(a.predicate),
         {:ok, object} <- object(link_kind, %{value: text}) do
      transact(actor, "Combined #{a.ref} and #{b.ref}", fn change ->
        lock_fact_slot!(a.subject_id, a.predicate)

        # Read the conflict and its facts again under the lock.
        case Repo.get!(Conflict, conflict.id) do
          %Conflict{status: :open} = conflict ->
            [a, b] = Enum.map(Conflict.fact_ids(conflict), &Repo.get!(Fact, &1))
            combine_locked(change, conflict, a, b, object)

          %Conflict{} ->
            {:error, :resolved}
        end
      end)
    else
      %Conflict{} -> {:error, :resolved}
      error -> error
    end
  end

  defp combine_locked(change, conflict, a, b, object) do
    valid_from =
      [a.valid_from, b.valid_from]
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime, fn -> now() end)

    key = object_key(object)

    fact =
      case Enum.find(standing_facts(a.subject_id, a.predicate), &(&1.object_key == key)) do
        # Forced, so change_rows records the fact the combine landed on even
        # when it was already confirmed, and Undo finds the slot.
        %Fact{} = equal ->
          equal |> Ecto.Changeset.change(review: :confirmed) |> Repo.update!(force: true)

        nil ->
          insert_fact!(%{
            subject_id: a.subject_id,
            predicate: a.predicate,
            object: object,
            project_id: a.project_id || b.project_id,
            qualifiers: Qualifiers.shared(a.qualifiers, b.qualifiers),
            valid_from: valid_from,
            status: :current,
            review: :confirmed
          })
      end

    sources =
      Repo.all(
        from fs in FactSource, where: fs.fact_id in ^[a.id, b.id], order_by: [asc: fs.inserted_at]
      )

    cite!(
      fact,
      sources
      |> Enum.uniq_by(& &1.source_id)
      |> Enum.map(&%{source_id: &1.source_id, excerpt: &1.excerpt})
    )

    # Ended as combined, with no valid_to, so a later merge keeps both
    # sides off the slot's timeline.
    for side <- [a, b], side.id != fact.id do
      side
      |> Ecto.Changeset.change(status: :replaced, replaced_by_id: fact.id, end_reason: :combined)
      |> Repo.update!()
    end

    receipt = "Combined into #{text_of(fact)} (#{fact.ref})."

    for side <- [a, b],
        item <- Pending.open_agent_changed_for_facts([side.id]),
        do: Pending.settle!(change, item, receipt)

    conflict =
      conflict
      |> Ecto.Changeset.change(status: :resolved, resolution: :combined)
      |> Repo.update!()

    for item <- Pending.open_for_conflict(conflict.id),
        do: Pending.settle!(change, item, receipt)

    settle_conflicts!(:owner, change, a.subject_id, a.predicate)
    {:ok, %{fact: Repo.get!(Fact, fact.id), conflict: conflict}}
  end

  defp resolution_receipt(:both, a, b), do: "Kept both #{a.ref} and #{b.ref}."
  defp resolution_receipt(:a, a, _b), do: "Kept #{text_of(a)} (#{a.ref})."
  defp resolution_receipt(:b, _a, b), do: "Kept #{text_of(b)} (#{b.ref})."

  ## Putting away

  @doc """
  The owner's way to put many facts of `project` (a project, its slug or its
  id) away in one change (ontic.ontology.req.put_away), by the rules of
  `Ontic.Ontology.PutAway`. `:subjects` lists the kinds of subject it takes.
  Decisions, people, projects, repos, notes and domains stay whatever it lists
  (`{:error, {:kinds_stay, kinds}}`).

  It answers the count, the count by kind, up to twenty examples and why the
  other facts of those kinds stay, and writes nothing. With `apply: true` it
  puts them away and answers the `change_id` that `undo/2` takes.
  """
  @spec put_away(actor(), Project.t() | String.t(), keyword()) ::
          {:ok, PutAway.survey()} | {:error, term()}
  def put_away(actor, project, opts)

  def put_away(actor, %Project{} = project, opts),
    do: with(:ok <- owner_only(actor), do: PutAway.run(actor, project, opts))

  def put_away(actor, key, opts) when is_binary(key) do
    with :ok <- owner_only(actor),
         %Project{} = project <- Ontic.Projects.get_by_id_or_slug(key, as: :owner) do
      PutAway.run(actor, project, opts)
    else
      nil -> {:error, :unknown_project}
      error -> error
    end
  end

  ## Retracting

  @doc """
  The owner's Retract on a fact (ontic.ontology.req.retract): the value was
  never true. One change retires the fact with end_reason retracted,
  settles the conflicts and `agent_changed` items that name it, and puts
  back what it replaced: a retracted standing fact's earlier values stand
  again (each one no other standing fact already holds), and a retracted
  fact in the history hands its earlier values on to what replaced it. On a
  single-valued slot, two values standing again open one conflict. Undo
  reverts it. The value stays retracted (`assert/3`, `replace/5` and the
  backfill merge answer `{:error, :retracted}`) until a source observed
  after the retraction says it again.
  """
  @spec retract(actor(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def retract(actor, fact_id, reason \\ nil) do
    with :ok <- owner_only(actor),
         {:ok, fact} <- live_fact(fact_id),
         :ok <- editable_predicate(fact) do
      why = if is_binary(reason) and String.trim(reason) != "", do: ": #{String.trim(reason)}"

      transact(actor, "Retracted #{fact.ref}#{why}", fn change ->
        lock_fact_slot!(fact.subject_id, fact.predicate)

        with {:ok, fact} <- live_fact(fact.id), do: retract_locked(change, fact)
      end)
    end
  end

  defp retract_locked(change, fact) do
    standing? = Fact.standing?(fact)

    fact =
      fact
      |> Ecto.Changeset.change(retired_at: now(), end_reason: :retracted)
      |> Repo.update!()

    for item <- Pending.open_agent_changed_for_facts([fact.id]),
        do: Pending.settle!(change, item, "Retracted #{text_of(fact)}.")

    # A row merged into the fact held the retracted value, so it goes too.
    earlier =
      Repo.all(
        from f in Fact,
          where:
            f.replaced_by_id == ^fact.id and is_nil(f.retired_at) and f.status == :replaced and
              (is_nil(f.end_reason) or f.end_reason != :merged),
          order_by: [asc_nulls_last: f.valid_from, asc: f.inserted_at]
      )

    restored = if standing?, do: stand_again!(earlier), else: hand_on!(earlier, fact)

    settle_conflicts!(:owner, change, fact.subject_id, fact.predicate)

    if restored != [] and Repo.get_by!(LinkKind, key: fact.predicate).cardinality == :one,
      do: same_time_conflicts!(:owner, change, standing_facts(fact.subject_id, fact.predicate))

    {:ok, %{fact: fact, restored: Enum.map(restored, &Repo.get!(Fact, &1.id))}}
  end

  # The values a retracted standing fact replaced stand again, unless a
  # standing fact already holds the value.
  defp stand_again!(earlier) do
    Enum.reduce(earlier, [], fn old, restored ->
      if Enum.any?(
           standing_facts(old.subject_id, old.predicate),
           &(&1.object_key == old.object_key)
         ) do
        restored
      else
        restand!(old, status: :current, valid_to: nil, replaced_by_id: nil, end_reason: nil)
        [old | restored]
      end
    end)
    |> Enum.reverse()
  end

  # A retracted fact in the history: what it replaced now runs to what
  # replaced it. Only a superseded fact ended where the retracted one began, so
  # only it gets a later end. What lost a conflict to it or was overridden did
  # not end at that time, and keeps what it has.
  defp hand_on!(earlier, fact) do
    for old <- earlier do
      old
      |> Ecto.Changeset.change(
        replaced_by_id: fact.replaced_by_id,
        valid_to: handed_end(old, fact.valid_to)
      )
      |> Repo.update!()
    end

    []
  end

  defp handed_end(%Fact{valid_to: %DateTime{} = own} = old, %DateTime{} = later) do
    if Fact.on_timeline?(old) and DateTime.after?(later, own), do: later, else: own
  end

  defp handed_end(old, _later), do: old.valid_to

  # Retraction memory: a value the owner retracted on a slot comes back only
  # with a source observed after they retracted it.
  # Follow merge links to keep the original receipt through merges and unmerges.
  defp retraction_scope("agreement", subject_id) do
    root = from n in Node, where: n.id == ^subject_id, select: %{id: n.id}

    merged =
      from n in Node, join: s in "topics", on: n.merged_into_id == s.id, select: %{id: n.id}

    from(f in Fact, as: :fact, join: s in "topics", on: f.subject_id == s.id)
    |> recursive_ctes(true)
    |> with_cte("topics", as: ^union(root, ^merged))
  end

  defp retraction_scope(_, subject_id),
    do: from(f in Fact, as: :fact, where: f.subject_id == ^subject_id)

  defp not_retracted(subject_id, predicate, key, sources) do
    retired_at =
      Repo.one(
        from f in retraction_scope(predicate, subject_id),
          where:
            f.predicate == ^predicate and f.object_key == ^key and f.end_reason == :retracted,
          order_by: [desc: f.retired_at],
          limit: 1,
          select: f.retired_at
      )

    if is_nil(retired_at) or Enum.any?(sources, &observed_after?(&1, retired_at)),
      do: :ok,
      else: {:error, :retracted}
  end

  # What was put away comes back when a person or an agent writes it, never
  # because Ontic collected it again.
  defp not_put_away(actor, opts, subject_id, predicate) do
    if PutAway.bars?(actor, opts, subject_id, predicate),
      do: {:error, :put_away},
      else: :ok
  end

  defp observed_after?(spec, at) do
    spec = Map.new(spec)

    observed =
      with id when is_binary(id) <- spec[:source_id],
           {:ok, id} <- cast_id(id) do
        Repo.one(from s in Source, where: s.id == ^id, select: s.observed_at)
      else
        _ -> usec(spec[:observed_at])
      end

    match?(%DateTime{}, observed) and DateTime.compare(observed, at) == :gt
  end

  @doc """
  Whether `value` (`object_id` or `value`) is retracted on a subject's
  predicate with no source in `sources` observed after the retraction, as
  `assert/3` decides. The backfill merge reads it before it folds.
  """
  @spec retracted?(String.t(), String.t(), map(), [source_spec()]) :: boolean()
  def retracted?(subject_id, predicate, object, sources) do
    key =
      case Map.new(object) do
        %{object_id: id} when is_binary(id) ->
          "node:" <> id

        %{value: value} ->
          value_key(predicate, value)
      end

    not_retracted(subject_id, predicate, key, sources) == {:error, :retracted}
  end

  # The object key of a value as its link kind types it, so "3" and 3 on a
  # number predicate name one value.
  defp value_key(predicate, value) do
    with {:ok, link_kind} <- link_kind(predicate),
         {:ok, typed} <- typed(link_kind, value) do
      object_key({:value, typed})
    else
      _misfit -> object_key({:value, value})
    end
  end

  ## Merging nodes and facts

  @doc """
  Merges `loser_id` into `survivor_id` (ontic.ontology.req.merge_nodes), in
  one change whose reason starts "Merged node". Two nodes of different
  kinds answer `{:error, :cross_kind}`, of different domains
  `{:error, :cross_domain}`, a node with itself `{:error, :same_node}`, and
  two nodes that each back a project `{:error, :both_projects}`.

  No fact changes its subject or object in place. Under the locks of every
  slot it touches, in sorted order, each standing fact naming the loser
  reads replaced with end_reason merged and `replaced_by_id` set to the
  survivor's equivalent fact or a new one. The target gains the old fact's
  sources and premises. A link from the survivor to itself retires instead.
  Agreements keep their revision history. Other single-valued slots follow
  world time and open a conflict if two values still stand. The survivor
  takes the loser's name and aliases as aliases. The
  loser is retired with `merged_into_id` set; projects and accounts that
  pointed at the loser point at the survivor. Undo refuses the change;
  `unmerge/2` reverses it. The merge travels to linked machines
  (`Ontic.Ontology.Sync.Things`). One that came from there gives its count as `rev:`
  and `cards: false`, so that it opens no item.
  """
  @spec merge_nodes(actor(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def merge_nodes(actor, survivor_id, loser_id, opts \\ []) do
    with {:ok, survivor} <- standing_node(survivor_id),
         {:ok, loser} <- standing_node(loser_id),
         :ok <- mergeable(survivor, loser) do
      transact(
        actor,
        "Merged node #{loser.name} into #{survivor.name}",
        fn change ->
          lock_slots!(loser, survivor)

          with {:ok, survivor} <- locked_node(survivor.id),
               {:ok, loser} <- locked_node(loser.id),
               :ok <- mergeable(survivor, loser),
               :ok <- merge_agreements(survivor, loser) do
            merge_locked(actor, change, survivor, loser, opts)
          end
        end,
        screen_reason: false
      )
    end
  end

  defp mergeable(%Node{id: id}, %Node{id: id}), do: {:error, :same_node}
  defp mergeable(%Node{kind_key: a}, %Node{kind_key: b}) when a != b, do: {:error, :cross_kind}
  defp mergeable(%Node{domain: a}, %Node{domain: b}) when a != b, do: {:error, :cross_domain}

  defp mergeable(%Node{kind_key: "decision", project_id: a}, %Node{project_id: b}) when a != b,
    do: {:error, :cross_project}

  defp mergeable(survivor, loser) do
    backs? = &Repo.exists?(from p in Project, where: p.node_id == ^&1.id)
    if backs?.(survivor) and backs?.(loser), do: {:error, :both_projects}, else: :ok
  end

  defp merge_agreements(%Node{kind_key: "decision"} = survivor, loser) do
    if standing_facts(survivor.id, "agreement") != [] and
         standing_facts(loser.id, "agreement") != [], do: {:error, :decision_changed}, else: :ok
  end

  defp merge_agreements(_, _), do: :ok

  defp locked_node(id) do
    case Repo.one(from n in Node, where: n.id == ^id, lock: "FOR UPDATE") do
      %Node{retired_at: nil} = node -> {:ok, node}
      _ -> {:error, {:unknown_node, id}}
    end
  end

  # Every (subject, predicate) slot a merge writes, the loser's and the
  # survivor's, locked in one sorted order so two merges never deadlock.
  defp lock_slots!(loser, survivor) do
    if loser.kind_key == "decision", do: lock_decisions!(loser.project_id)

    agreements =
      if loser.kind_key == "decision",
        do: [{loser.id, "agreement"}, {survivor.id, "agreement"}],
        else: []

    loser
    |> naming_facts()
    |> Enum.flat_map(fn f ->
      [{f.subject_id, f.predicate}, {moved_id(f.subject_id, loser, survivor), f.predicate}]
    end)
    |> Enum.concat(agreements)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn {subject_id, predicate} -> lock_fact_slot!(subject_id, predicate) end)
  end

  # The standing facts that name a node as subject or object.
  defp naming_facts(%Node{id: id}) do
    Repo.all(
      from f in Fact,
        where:
          (f.subject_id == ^id or f.object_node_id == ^id) and is_nil(f.retired_at) and
            f.status != :replaced,
        order_by: [asc: f.inserted_at]
    )
  end

  defp moved_id(id, %Node{id: id}, %Node{id: survivor_id}), do: survivor_id
  defp moved_id(id, _loser, _survivor), do: id

  defp merge_locked(actor, change, survivor, loser, opts) do
    cards = Keyword.take(opts, [:cards])
    facts = naming_facts(loser)
    moved = Enum.map(facts, &move_fact!(&1, loser, survivor))

    slots =
      for f <- facts,
          slot <- [
            {f.subject_id, f.predicate},
            {moved_id(f.subject_id, loser, survivor), f.predicate}
          ],
          uniq: true,
          do: slot

    Enum.each(slots, fn {subject_id, predicate} ->
      settle_conflicts!(actor, change, subject_id, predicate, cards)
    end)

    # Ordering never demotes a value the owner reviewed, so two values can
    # still stand on a single-valued slot. They hear about each such pair.
    for {subject_id, predicate} <- slots,
        subject_id != loser.id,
        predicate != "agreement",
        Repo.get_by!(LinkKind, key: predicate).cardinality == :one do
      order!(actor, change, subject_id, predicate, cards)
      same_time_conflicts!(actor, change, standing_facts(subject_id, predicate), cards)
    end

    aliases = Enum.uniq(survivor.aliases ++ [loser.name | loser.aliases]) -- [survivor.name]

    survivor =
      survivor
      |> Ecto.Changeset.change(aliases: aliases, alias_keys: Node.alias_keys(aliases))
      |> Repo.update!()

    loser =
      loser
      |> Ecto.Changeset.change(retired_at: now(), merged_into_id: survivor.id)
      |> Repo.update!()

    Things.merged!(survivor, loser, opts[:rev])
    repoint!(loser.id, survivor.id)
    if Keyword.get(opts, :cards, true), do: report_loops!(actor, survivor, loser, moved)

    {:ok,
     %{
       survivor: survivor,
       loser: loser,
       moved: for({from, to} <- moved, do: %{from: from, to: to}),
       change_id: change.id
     }}
  end

  # One standing fact naming the loser: the survivor's equal fact cites its
  # sources, or a new fact holds the statement, and the old one reads
  # replaced by it. A link from the survivor to itself is retired.
  defp move_fact!(fact, loser, survivor) do
    subject_id = moved_id(fact.subject_id, loser, survivor)
    object_id = fact.object_node_id && moved_id(fact.object_node_id, loser, survivor)

    if object_id && object_id == subject_id do
      fact |> Ecto.Changeset.change(retired_at: now(), end_reason: :merged) |> Repo.update!()
      {fact.id, nil}
    else
      object = if object_id, do: {:node, %Node{id: object_id}}, else: {:value, fact.value}
      key = object_key(object)

      target =
        Enum.find(standing_facts(subject_id, fact.predicate), &(&1.object_key == key)) ||
          insert_fact!(
            %{
              subject_id: subject_id,
              predicate: fact.predicate,
              object: object,
              project_id: fact.project_id,
              qualifiers: fact.qualifiers,
              valid_from: fact.valid_from,
              status: :current,
              review: fact.review,
              agent_changed: fact.agent_changed
            },
            links: :unchecked
          )

      copy_sources!(fact, target)
      copy_derivations!(fact, target)

      fact
      |> Ecto.Changeset.change(status: :replaced, replaced_by_id: target.id, end_reason: :merged)
      |> Repo.update!()

      {fact.id, target.id}
    end
  end

  # A merge never refuses a link, so a loop it closes in an acyclic link
  # kind opens one report item per link kind naming the links on it, for
  # the owner to retract one. Every new loop runs through a moved link.
  defp report_loops!(actor, survivor, loser, moved) do
    ids = for {_from, to} <- moved, to != nil, uniq: true, do: to

    from(f in Fact,
      join: k in LinkKind,
      on: k.key == f.predicate,
      where: f.id in ^ids and k.acyclic and not is_nil(f.object_node_id),
      where: is_nil(f.retired_at) and f.status != :replaced,
      order_by: [asc: f.ref],
      select: {k.label, f}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {label, f} ->
      case loop_refs(f.predicate, [f.object_node_id], f.subject_id, %{f.object_node_id => nil}) do
        [] -> []
        refs -> [{label, [f.ref | refs]}]
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.each(fn {label, loops} ->
      refs = loops |> List.flatten() |> Enum.uniq() |> Enum.sort()

      Pending.open!(actor, %{
        kind: :report,
        summary:
          "Merging #{loser.name} into #{survivor.name} made a loop of #{label} links: " <>
            "#{Enum.join(refs, ", ")}. Retract one of them to break it.",
        refs: %{"about" => "loop", "node_id" => survivor.id, "fact_refs" => refs},
        project_id: survivor.project_id
      })
    end)
  end

  # The refs of one shortest path of standing `predicate` links from the
  # frontier to `to`, found breadth first, or [] when there is none.
  defp loop_refs(_predicate, [], _to, _parents), do: []

  defp loop_refs(predicate, frontier, to, parents) do
    edges =
      Repo.all(
        from f in Fact,
          where: f.predicate == ^predicate and f.subject_id in ^frontier,
          where: is_nil(f.retired_at) and f.status != :replaced and not is_nil(f.object_node_id),
          order_by: [asc: f.ref],
          select: {f.subject_id, f.object_node_id, f.ref}
      )

    {parents, next} =
      Enum.reduce(edges, {parents, []}, fn {from, to, ref}, {parents, next} ->
        if Map.has_key?(parents, to),
          do: {parents, next},
          else: {Map.put(parents, to, {from, ref}), [to | next]}
      end)

    if Map.has_key?(parents, to),
      do: trace(parents, to, []),
      else: loop_refs(predicate, Enum.reverse(next), to, parents)
  end

  defp trace(parents, node, refs) do
    case Map.fetch!(parents, node) do
      nil -> refs
      {from, ref} -> trace(parents, from, [ref | refs])
    end
  end

  defp copy_derivations!(source, target) do
    # An equal fact on the survivor may already support one of these premises.
    direct =
      from d in Derivation.active(),
        where: d.premise_fact_id == ^target.id,
        select: %{id: d.derived_fact_id}

    indirect =
      from d in Derivation.active(),
        join: p in "dependents",
        on: d.premise_fact_id == p.id,
        select: %{id: d.derived_fact_id}

    premises =
      from(d in Derivation.active(),
        where: d.derived_fact_id == ^source.id,
        where: d.premise_fact_id not in subquery(from p in "dependents", select: p.id),
        select: {d.premise_fact_id, d.settled_at}
      )
      |> recursive_ctes(true)
      |> with_cte("dependents", as: ^union(direct, ^indirect))
      |> Repo.all()

    insert_derivations!(target.id, premises)
  end

  defp copy_sources!(from, to) do
    cite!(
      to,
      Repo.all(
        from fs in FactSource,
          where: fs.fact_id == ^from.id,
          order_by: [asc: fs.inserted_at],
          select: %{source_id: fs.source_id, excerpt: fs.excerpt}
      )
    )
  end

  defp repoint!(from, to) do
    at = now()

    Repo.update_all(from(p in Project, where: p.node_id == ^from),
      set: [node_id: to, updated_at: at]
    )

    Repo.update_all(from(p in Project, where: p.repo_node_id == ^from),
      set: [repo_node_id: to, updated_at: at]
    )

    Repo.update_all(from(a in Ontic.People.Account, where: a.node_id == ^from),
      set: [node_id: to, updated_at: at]
    )
  end

  @doc """
  The owner's Unmerge on a node merge: `id` names the merge's change or the
  merged node. One change, naming the merge in `undoes_change_id`, puts
  back every node, fact, project and account row the merge updated, retires
  each fact and derivation it inserted and closes each conflict it opened.
  A merge a later change built on answers `{:error, :changed_since}`, and anything else
  `{:error, :not_found}`.
  """
  @spec unmerge(actor(), String.t()) :: {:ok, Ledger.Change.t()} | {:error, term()}
  def unmerge(actor, id) do
    with :ok <- owner_only(actor),
         %Ledger.Change{} = merge <- merge_change(id) || {:error, :not_found},
         rows = undo_rows(merge.id, @unmerge_restorable),
         :ok <- unchanged_since(merge.id, rows),
         :ok <- names_free(rows) do
      transact(
        actor,
        "Unmerged: #{merge.reason}",
        fn change ->
          parts =
            for %{table: "nodes", row_id: id} <- rows,
                Repo.get!(Node, id).merged_into_id,
                uniq: true,
                do: id

          revert_rows!(change, rows, @unmerge_restorable)

          for {subject_id, predicate} <- slots(rows),
              do: settle_conflicts!(actor, change, subject_id, predicate)

          for id <- parts do
            Things.apart!(id)
            find_back!(actor, change, Repo.get!(Node, id))
          end

          {:ok, merge}
        end,
        undoes_change_id: merge.id,
        screen_reason: false
      )
    end
  end

  # A new thing can have the old name by now.
  defp names_free(rows) do
    taken? =
      Enum.any?(for(%{table: "nodes", row_id: id} <- rows, uniq: true, do: id), fn id ->
        node = Repo.get!(Node, id)

        opts = [
          domain: node.domain,
          project_id: node.project_id,
          domain_only: true,
          aliases: false
        ]

        node.merged_into_id != nil and node_named(node.kind_key, node.name, opts) != nil
      end)

    if taken?, do: {:error, :changed_since}, else: :ok
  end

  @doc false
  # Takes apart what another machine took apart (`Ontic.Ontology.Sync.Things`). Facts changed
  # since the merge, as facts travel, so this goes fact by fact where `unmerge/2` takes all or
  # nothing: what this machine's merge moved and nobody changed since goes back. The facts that
  # another machine's merge moved come back from there.
  def take_apart(row) do
    system = {:system, :fact_sync}
    goes = row.goes_id && Repo.get(Node, row.goes_id)
    merge = goes && goes.merged_into_id && merge_change(goes.id)

    result =
      transact(
        system,
        "Unmerged: #{row.goes_name}",
        fn change ->
          thing =
            cond do
              merge -> part!(system, change, merge, goes)
              row.stays_id -> unname!(row)
              true -> nil
            end

          if thing, do: find_back!(system, change, thing)
          {:ok, thing}
        end,
        [screen_reason: false] ++ if(merge, do: [undoes_change_id: merge.id], else: [])
      )

    with {:ok, _thing} <- result, do: :ok
  end

  defp part!(actor, change, merge, goes) do
    rows = undo_rows(merge.id, @unmerge_restorable)
    free = Enum.filter(rows, &(unchanged_since(merge.id, [&1]) == :ok))
    kept = MapSet.new(rows -- free, &{&1.table, &1.row_id})
    came = for %{table: "facts", op: "INSERT", row_id: id} <- rows, into: MapSet.new(), do: id

    # A fact that moved and the one that holds its statement since go back together. When the
    # first one leads somewhere else by now, the second one stays, or nothing would say it.
    pairs =
      for %{table: "facts", op: "UPDATE", row_id: id} <- rows,
          id not in came,
          %Fact{replaced_by_id: "" <> _ = into} <- [Repo.get!(Fact, id)],
          into in came,
          do: {id, into}

    alone = for id <- came, not List.keymember?(pairs, id, 1), into: MapSet.new(), do: id

    stay =
      for {id, into} <- pairs,
          {"facts", id} in kept or {"facts", into} in kept,
          reduce: alone do
        stay -> stay |> MapSet.put(into) |> MapSet.put(id)
      end

    stay = for {id, into} <- pairs, into in stay, into: stay, do: id

    back =
      Enum.reject(free, &(&1.table == "nodes" or (&1.table == "facts" and &1.row_id in stay)))

    revert_rows!(change, back, @unmerge_restorable)

    for {subject_id, predicate} <- slots(rows),
        do: settle_synced!(actor, change, subject_id, predicate)

    stand_again!(rows, goes)
  end

  # The thing stands by itself, and the other one loses the names the merge gave it.
  defp stand_again!(rows, goes) do
    if node_named(goes.kind_key, goes.name,
         domain: goes.domain,
         domain_only: true,
         aliases: false
       ) == nil do
      for %{table: "nodes", row_id: id, old: %{} = old} <- rows, id != goes.id do
        stays = Repo.get!(Node, id)
        had = old["aliases"] || []
        given = [goes.name | goes.aliases] -- had
        name!(stays, stays.aliases -- given)
      end

      goes |> Ecto.Changeset.change(retired_at: nil, merged_into_id: nil) |> Repo.update!()
    end
  end

  # The thing was never here. It comes to be only when a fact came about it.
  defp unname!(row) do
    if row.added do
      stays = Repo.get!(Node, row.stays_id)
      name!(stays, stays.aliases -- [row.added])
    end

    thing = %Node{kind_key: row.kind_key, name_key: row.goes_key, domain: row.domain}

    if Things.landed(thing) != [] do
      own = [domain: row.domain, domain_only: true, aliases: false]
      attrs = %{kind_key: row.kind_key, name: row.goes_name, domain: row.domain}
      node_named(row.kind_key, row.goes_name, own) || insert_new_node!(attrs, row.goes_key)
    end
  end

  defp name!(node, aliases) do
    node
    |> Ecto.Changeset.change(aliases: aliases, alias_keys: Node.alias_keys(aliases))
    |> Repo.update!()
  end

  @doc false
  # Gives `node` another name in a change of its own. Answers the name, or nil when it had it.
  def name_too(%Node{} = node, name) do
    key = Node.normalize(name)

    if key != node.name_key and key not in node.alias_keys do
      {:ok, _node} =
        transact(
          {:system, :fact_sync},
          "Named #{node.name} #{name} too",
          fn _change -> {:ok, name!(node, node.aliases ++ [name])} end,
          screen_reason: false
        )

      name
    end
  end

  @doc false
  # The facts that came about a thing that is a part of `stays` here stand about `stays`, also
  # when it was a part of another one before.
  def bring_along(kind, name_key, %Node{} = stays) do
    thing = %Node{kind_key: kind, name_key: name_key, domain: stays.domain}

    astray =
      for {landed, fact} <- Things.landed(thing), end_of(fact, landed) != stays.id, do: landed

    if astray != [] do
      system = {:system, :fact_sync}

      {:ok, _} =
        transact(
          system,
          "Moved facts to #{stays.name}",
          fn change -> {:ok, stand_about!(system, change, astray, stays)} end,
          screen_reason: false
        )
    end

    :ok
  end

  defp end_of(fact, %{side: "subject"}), do: fact.subject_id
  defp end_of(fact, _landed), do: fact.object_node_id

  # The facts that came about `thing` while it was a part of another one stand about it again.
  defp find_back!(actor, change, thing) do
    landed = for {landed, _fact} <- Things.landed(thing), do: landed
    stand_about!(actor, change, landed, thing)
    Enum.each(landed, &Repo.delete!/1)
  end

  defp stand_about!(actor, change, landed, thing) do
    slots =
      for %{fact_id: id} = landed <- landed do
        # The same fact can have landed on both sides.
        fact = Repo.get!(Fact, id)

        new =
          if landed.side == "subject",
            do: %{subject_id: thing.id},
            else: %{object_node_id: thing.id, object_key: object_key({:node, thing})}

        at = Map.merge(Map.take(fact, [:subject_id, :predicate, :object_key]), new)

        taken? =
          Fact.standing?(fact) and
            Enum.any?(
              standing_facts(at.subject_id, at.predicate),
              &(&1.object_key == at.object_key and &1.id != fact.id)
            )

        if not taken?, do: fact |> Ecto.Changeset.change(new) |> Repo.update!()
        [{fact.subject_id, fact.predicate}, {at.subject_id, at.predicate}]
      end

    for {subject_id, predicate} <- slots |> List.flatten() |> Enum.uniq(),
        do: settle_synced!(actor, change, subject_id, predicate)
  end

  defp merge_change(id) do
    with {:ok, id} <- cast_id(id) do
      case Repo.get(Ledger.Change, id) do
        %Ledger.Change{} = change ->
          if node_merge?(change), do: change

        nil ->
          Repo.one(
            from c in Ledger.Change,
              join: r in "change_rows",
              on: r.change_id == c.id,
              where:
                r.table_name == "nodes" and r.row_id == ^id and r.op == "UPDATE" and
                  starts_with(c.reason, "Merged node "),
              order_by: [desc: c.at],
              limit: 1
          )
      end
    else
      _ -> nil
    end
  end

  defp node_merge?(%Ledger.Change{reason: reason}),
    do: is_binary(reason) and String.starts_with?(reason, "Merged node ")

  @doc """
  The owner's Keep separate on a proposed node merge: the pair leaves the
  near-match review list for good. One change; a pair already rejected
  writes nothing.
  """
  @spec reject_merge(actor(), String.t(), String.t()) ::
          {:ok, MergeRejection.t()} | {:error, term()}
  def reject_merge(actor, a_id, b_id) do
    with {:ok, a} <- cast_id(a_id) |> ok_or(:not_found),
         {:ok, b} <- cast_id(b_id) |> ok_or(:not_found),
         false <- a == b,
         {a, b} = MergeRejection.ordered(a, b) do
      case Repo.get_by(MergeRejection, node_a_id: a, node_b_id: b) do
        %MergeRejection{} = rejection ->
          {:ok, rejection}

        nil ->
          names = Repo.all(from n in Node, where: n.id in ^[a, b], select: n.name)

          transact(
            actor,
            "Not the same: #{Enum.join(names, " and ")}",
            fn _change ->
              {:ok, Repo.insert!(%MergeRejection{node_a_id: a, node_b_id: b})}
            end,
            screen_reason: false
          )
      end
    else
      true -> {:error, :same_node}
      error -> error
    end
  end

  defp ok_or({:ok, value}, _reason), do: {:ok, value}
  defp ok_or(_error, reason), do: {:error, reason}

  @doc """
  Folds the standing value fact `loser_id` into `survivor_id`, a standing
  fact of the same subject and predicate (ontic.ontology.req.merge_facts):
  the survivor cites every source the loser cites, and the loser reads
  replaced by it with end_reason merged, in one change Undo reverts.
  """
  @spec merge_facts(actor(), String.t(), String.t()) :: {:ok, Fact.t()} | {:error, term()}
  def merge_facts(actor, survivor_id, loser_id) do
    with {:ok, survivor} <- standing_fact(survivor_id),
         {:ok, loser} <- standing_fact(loser_id),
         :ok <- editable_predicate(survivor),
         :ok <- editable_predicate(loser),
         :ok <- fact_mergeable(survivor, loser) do
      transact(
        actor,
        "Merged fact #{loser.ref} into #{survivor.ref}",
        fn change ->
          lock_fact_slot!(survivor.subject_id, survivor.predicate)

          with {:ok, survivor} <- standing_fact(survivor.id),
               {:ok, loser} <- standing_fact(loser.id) do
            copy_sources!(loser, survivor)

            loser
            |> Ecto.Changeset.change(
              status: :replaced,
              replaced_by_id: survivor.id,
              end_reason: :merged
            )
            |> Repo.update!()

            for item <- Pending.open_agent_changed_for_facts([loser.id]),
                do: Pending.settle!(change, item, "Merged into #{text_of(survivor)}.")

            settle_conflicts!(actor, change, survivor.subject_id, survivor.predicate)
            {:ok, Repo.get!(Fact, survivor.id)}
          end
        end,
        screen_reason: false
      )
    end
  end

  defp fact_mergeable(%Fact{id: id}, %Fact{id: id}), do: {:error, :same_fact}

  defp fact_mergeable(a, b) do
    if a.subject_id == b.subject_id and a.predicate == b.predicate,
      do: :ok,
      else: {:error, :not_one_slot}
  end

  ## Ordering a slot by world time

  @doc """
  Orders a single-valued (subject, predicate) by world time inside the
  caller's `change` (ontic.backfill.merge_world_time_order): the values at
  one time end where the next time's values start, reading replaced by the
  first of them with end_reason superseded, and the values at the latest
  time stand; two or more there disagree, as `same_time_conflicts!/3` has
  them. A conflict's loser, a value overridden, combined, retracted or
  merged, and a fact with no world time stay off the timeline. Facts in an
  open conflict keep their state, and a fact the owner confirmed or corrected
  never goes from current to replaced. When ordering ends an agent's change
  to a fact they reviewed, its agent_changed item settles in the same change.
  Answers how many rows it wrote and conflicts it opened.
  """
  @spec order!(actor(), Ledger.Change.t(), String.t(), String.t()) :: non_neg_integer()
  def order!(actor, change, subject_id, predicate, opts \\ [])
  def order!(_actor, _change, _subject_id, "agreement", _opts), do: 0

  def order!(actor, change, subject_id, predicate, opts) do
    if predicate == "note", do: lock_notes!(subject_id)
    {changes, latest} = reordered(subject_id, predicate)

    # Replaced first, so a value that stands again never meets an equal one
    # still standing.
    changes
    |> Enum.sort_by(fn {_fact, attrs} -> attrs.status == :current end)
    |> Enum.each(fn {fact, attrs} -> fact |> Ecto.Changeset.change(attrs) |> Repo.update!() end)

    demoted!(change, changes)
    length(changes) + same_time_conflicts!(actor, change, latest, opts)
  end

  @doc false
  # Whether ordering the slot would write anything: rows out of order, or
  # more than one value at the latest time.
  @spec ordered?(String.t(), String.t()) :: boolean()
  def ordered?(_subject_id, "agreement"), do: true

  def ordered?(subject_id, predicate) do
    {changes, latest} = reordered(subject_id, predicate)
    changes == [] and length(latest) <= 1
  end

  defp demoted!(change, changes) do
    for {%Fact{status: :current} = fact, %{status: :replaced, replaced_by_id: by}} <- changes,
        item <- Pending.open_for(:agent_changed, "fact_id", fact.id) do
      by = Repo.get!(Fact, by)

      Pending.settle!(
        change,
        item,
        "Settled: #{fact.ref} was replaced by #{by.ref} in world time."
      )
    end
  end

  # What the slot should read in world time: `{changes, latest}`.
  defp reordered(subject_id, predicate) do
    facts =
      Repo.all(
        from f in Fact,
          where:
            f.subject_id == ^subject_id and f.predicate == ^predicate and is_nil(f.retired_at),
          order_by: [asc_nulls_last: f.valid_from, asc: f.inserted_at],
          preload: [:object_node]
      )

    groups =
      facts
      |> Enum.reject(fn f ->
        f.valid_from == nil or f.review == :overridden or not Fact.on_timeline?(f)
      end)
      |> Enum.sort_by(&{DateTime.to_unix(&1.valid_from, :microsecond), slot_text(&1)})
      |> Enum.chunk_by(&DateTime.to_unix(&1.valid_from, :microsecond))

    {earlier, latest} = Enum.split(groups, -1)
    latest = List.flatten(latest)

    ends =
      for {group, [lead | _]} <- Enum.zip(earlier, Enum.drop(groups, 1)), fact <- group do
        {fact,
         %{
           status: :replaced,
           valid_to: lead.valid_from,
           replaced_by_id: lead.id,
           end_reason: :superseded
         }}
      end

    stands =
      for fact <- latest,
          do: {fact, %{status: :current, valid_to: nil, replaced_by_id: nil, end_reason: nil}}

    changes = Enum.filter(ends ++ stands, fn {fact, attrs} -> reorders?(fact, attrs) end)

    # A value stands again only when no other fact holding it stands after
    # these changes, since one standing fact per value is a unique index.
    status = Map.new(changes, fn {fact, attrs} -> {fact.id, attrs.status} end)
    standing = for f <- facts, Map.get(status, f.id, f.status) != :replaced, do: f

    changes =
      Enum.reject(changes, fn {fact, attrs} ->
        attrs.status == :current and
          Enum.any?(standing, &(&1.id != fact.id and &1.object_key == fact.object_key))
      end)

    {changes, latest}
  end

  # Only current and replaced facts move: a fact in conflict keeps its
  # state, and a fact the owner confirmed or corrected never goes from current
  # to replaced here.
  defp reorders?(fact, attrs) do
    demoted? =
      fact.status == :current and attrs.status == :replaced and fact.review != :unreviewed

    fact.status in [:current, :replaced] and not demoted? and
      Map.take(fact, Map.keys(attrs)) != attrs
  end

  # A fact's value as the merge compares it, its node's name for a link.
  defp slot_text(%Fact{object_node: %Node{name_key: name_key}}), do: name_key
  defp slot_text(%Fact{value_text: nil}), do: ""
  defp slot_text(%Fact{value_text: value_text}), do: Node.normalize(value_text)

  ## Sources

  @gone_after_hours 24

  @doc """
  Counts a definite not-found from a source's origin (`:not_found` or
  `{:not_found, detail}`). The first one only sets `first_not_found_at`; a
  second at least #{@gone_after_hours} hours later marks the source gone. A
  not-found read with another domain's credentials says nothing about the
  source, so with `domain:` (the domain whose login read it) other than the
  source's own it answers `:kept`, as any other outcome does (a timeout, a
  connection error, an mcpd restart, an expired login). Facts citing a gone
  source keep their rows. Option `at:` is the read's time (default now).
  """
  @spec source_gone(String.t(), term(), actor(), keyword()) ::
          {:ok, Source.t()} | :kept | {:error, term()}
  def source_gone(source_id, outcome, actor \\ {:system, :sources}, opts \\ [])

  def source_gone(source_id, outcome, actor, opts)
      when outcome == :not_found or (is_tuple(outcome) and elem(outcome, 0) == :not_found) do
    at = usec(opts[:at]) || now()

    with {:ok, id} <- cast_id(source_id) |> ok_or(:not_found),
         %Source{} = source <- Repo.get(Source, id) || {:error, :not_found},
         true <- own_domain?(source, opts[:domain]) || :kept do
      not_found!(actor, source, at)
    end
  end

  def source_gone(_source_id, _outcome, _actor, _opts), do: :kept

  defp not_found!(_actor, %Source{gone_at: %DateTime{}} = source, _at), do: {:ok, source}

  defp not_found!(actor, %Source{first_not_found_at: nil} = source, at) do
    transact(actor, "The origin did not find #{source.kind} #{source.locator_key}", fn _ ->
      source |> Ecto.Changeset.change(first_not_found_at: at) |> Repo.update()
    end)
  end

  defp not_found!(actor, source, at) do
    if DateTime.diff(at, source.first_not_found_at, :hour) >= @gone_after_hours do
      transact(actor, "The origin no longer has #{source.kind} #{source.locator_key}", fn _ ->
        source |> Ecto.Changeset.change(gone_at: at) |> Repo.update()
      end)
    else
      {:ok, source}
    end
  end

  # A source with no project counts as personal.
  defp own_domain?(_source, nil), do: true

  defp own_domain?(source, domain) do
    own =
      case source.project_id do
        nil -> :personal
        id -> Repo.one(from p in Project, where: p.id == ^id, select: p.domain)
      end

    own == domain
  end

  @doc """
  A successful read of a source from its origin: clears any not-found it
  counted and its gone mark, so its facts stop reading source gone. A
  source with neither writes nothing and answers `:kept`.
  """
  @spec source_found(String.t(), actor()) :: {:ok, Source.t()} | :kept | {:error, term()}
  def source_found(source_id, actor \\ {:system, :sources}) do
    with {:ok, id} <- cast_id(source_id) |> ok_or(:not_found),
         %Source{} = source <- Repo.get(Source, id) || {:error, :not_found} do
      if source.gone_at || source.first_not_found_at do
        transact(actor, "Read #{source.kind} #{source.locator_key} again", fn _ ->
          source
          |> Ecto.Changeset.change(gone_at: nil, first_not_found_at: nil)
          |> Repo.update()
        end)
      else
        :kept
      end
    end
  end

  ## Reads

  @doc """
  A fact by ref or id, or a node by id, as `as:` may see it:
  `{:ok, %Fact{}}`, `{:ok, %Node{}}` or `{:error, :not_found}`. A node
  comes with its read-time state (`with_live/2`), and a fact with its
  premises and review flag (`review_state/2`).
  """
  @spec get(String.t(), keyword()) :: {:ok, Fact.t() | Node.t()} | {:error, :not_found}
  def get(id_or_ref, opts \\ []) do
    scope = scope(opts)

    with {:error, :unknown_fact} <- fetch_fact(id_or_ref, scope),
         {:ok, id} <- Ontic.UUID.cast_text(id_or_ref),
         %Node{} = node <- Repo.one(from n in visible_nodes(scope), where: n.id == ^id) do
      {:ok, with_live(node, opts)}
    else
      {:ok, %Fact{} = fact} -> {:ok, review_state(fact, opts)}
      _not_found -> {:error, :not_found}
    end
  end

  @doc """
  Whether a fact that `subject_id` `predicate` the node `object_id` stands
  (not retired, not replaced). A writer that only wants the link to exist
  asks first, so a link already there writes no change.
  """
  @spec standing?(String.t(), String.t(), String.t()) :: boolean()
  def standing?(subject_id, predicate, object_id) do
    key = "node:" <> object_id

    Repo.exists?(
      from f in Fact,
        where:
          f.subject_id == ^subject_id and f.predicate == ^predicate and f.object_key == ^key and
            is_nil(f.retired_at) and f.status != :replaced
    )
  end

  @doc """
  The nodes among `ids` that `as:` may see (`get/2`'s rule), by id, in one
  query. An id left out names a node outside the scope, or none.
  """
  @spec visible_nodes([String.t()], keyword()) :: %{String.t() => Node.t()}
  def visible_nodes([], _opts), do: %{}

  def visible_nodes(ids, opts) do
    ids = for id <- ids, {:ok, id} <- [Ecto.UUID.cast(id)], uniq: true, do: id

    from(n in visible_nodes(scope(opts)), where: n.id in ^ids, select: {n.id, n})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Sets a fact's read-time review state (ontic.ontology.req.derivations_review):
  `derived_from`, the refs of the premises it was derived from that `as:`
  may see, and `needs_review`, true while the fact stands and one of its
  premises no longer stands (replaced or retired, by any write) on a
  derivation the owner has not settled with Confirm. Nothing is stored: Undo
  of the write that retired a premise clears the flag by itself.
  """
  @spec review_state(Fact.t(), keyword()) :: Fact.t()
  def review_state(%Fact{id: id} = fact, opts \\ []) do
    from(f in Fact, as: :fact, where: f.id == ^id, select: f)
    |> with_review(scope(opts))
    |> Repo.one()
    |> case do
      nil -> fact
      read -> Map.merge(fact, Map.take(read, [:derived_from, :needs_review, :there]))
    end
  end

  @doc false
  defmacro needs_review(fact) do
    quote do
      fragment(
        """
        (? IS NULL AND ? <> 'replaced' AND EXISTS (SELECT 1 FROM fact_derivations d
          JOIN facts p ON p.id = d.premise_fact_id
          WHERE d.derived_fact_id = ? AND d.retired_at IS NULL AND d.settled_at IS NULL
            AND (p.status = 'replaced'
              OR (p.retired_at IS NOT NULL AND coalesce(p.end_reason, '') <> 'put_away'))))
        """,
        unquote(fact).retired_at,
        unquote(fact).status,
        unquote(fact).id
      )
    end
  end

  @doc """
  Selects `needs_review` (`review_state/2`) into a query whose fact binding
  is named `:fact`, using a single non-correlated left join instead of a
  per-row correlated `EXISTS` subquery.
  """
  @spec with_needs_review(Ecto.Query.t()) :: Ecto.Query.t()
  def with_needs_review(query) do
    from [fact: f] in query,
      left_join: nr in subquery(needs_review_subquery()),
      on: nr.fact_id == f.id,
      left_join: there in subquery(Said.waiting()),
      on: there.fact_id == f.id,
      select_merge: %{
        needs_review:
          boolean(is_nil(f.retired_at) and f.status != :replaced and not is_nil(nr.fact_id)),
        there: %{what: there.what, machine: there.machine}
      }
  end

  @doc false
  @spec needs_review_subquery() :: Ecto.Query.t()
  def needs_review_subquery do
    waiting = from w in subquery(Said.waiting()), select: %{fact_id: w.fact_id}

    from d in Derivation,
      join: p in Fact,
      as: :premise,
      on: p.id == d.premise_fact_id,
      where: is_nil(d.retired_at) and is_nil(d.settled_at),
      where: ^Derivation.fallen(),
      select: %{fact_id: d.derived_fact_id},
      union: ^waiting
  end

  @doc """
  Returns the `MapSet` of fact IDs among `fact_ids` that have at least one
  unsettled, active derivation whose premise no longer stands, or that
  something from a linked machine waits on (`Ontic.Ontology.Sync.Said`).

  Uses one batched `WHERE d.derived_fact_id = ANY($1)` join instead of a
  correlated `EXISTS` subquery per fact row.
  """
  @spec needs_review_for([Ecto.UUID.t()]) :: MapSet.t(Ecto.UUID.t())
  def needs_review_for([]), do: MapSet.new()

  def needs_review_for(fact_ids) when is_list(fact_ids) do
    ids = Enum.uniq(fact_ids)

    from(d in Derivation,
      join: p in Fact,
      as: :premise,
      on: p.id == d.premise_fact_id,
      where: d.derived_fact_id in ^ids,
      where: is_nil(d.retired_at) and is_nil(d.settled_at),
      where: ^Derivation.fallen(),
      distinct: true,
      select: d.derived_fact_id
    )
    |> Repo.all()
    |> Enum.concat(ids |> Said.there() |> Map.keys())
    |> MapSet.new()
  end

  @doc """
  Sets `:needs_review` on a list of `%Fact{}` structs or maps (or a single
  `%Fact{}`) using one batched `needs_review_for/1` query.
  """
  @spec attach_needs_review([Fact.t() | map()] | Fact.t() | nil) ::
          [Fact.t() | map()] | Fact.t() | nil
  def attach_needs_review(nil), do: nil
  def attach_needs_review([]), do: []

  def attach_needs_review(%Fact{} = fact) do
    [updated] = attach_needs_review([fact])
    updated
  end

  def attach_needs_review(facts) when is_list(facts) do
    standing_ids =
      for f <- facts,
          is_nil(Map.get(f, :retired_at)) and Map.get(f, :status) != :replaced,
          do: Map.get(f, :id)

    flagged = needs_review_for(standing_ids)

    Enum.map(facts, fn fact ->
      Map.put(fact, :needs_review, MapSet.member?(flagged, Map.get(fact, :id)))
    end)
  end

  # Selects a fact's review state into the read that loads it, so it costs
  # no statement of its own. A premise outside the view's domain is left
  # out of derived_from but still flags the fact.
  defp with_review(query, scope) do
    query
    |> with_needs_review()
    |> select_merge([fact: f], %{
      derived_from:
        type(
          list_of(
            "p.ref",
            """
            FROM fact_derivations d
              JOIN facts p ON p.id = d.premise_fact_id
              JOIN nodes ps ON ps.id = p.subject_id
              LEFT JOIN nodes po ON po.id = p.object_node_id
              LEFT JOIN projects pp ON pp.id = p.project_id
              LEFT JOIN projects psp ON psp.id = ps.project_id
              LEFT JOIN projects pop ON pop.id = po.project_id
              WHERE d.derived_fact_id = ? AND d.retired_at IS NULL
                AND (? OR (ps.domain = 'work' AND (po.id IS NULL OR po.domain = 'work')
                  AND (pp.id IS NULL OR pp.domain = 'work')
                  AND (psp.id IS NULL OR psp.domain = 'work')
                  AND (pop.id IS NULL OR pop.domain = 'work')))
              ORDER BY p.ref
            """,
            [f.id, ^scope.personal]
          ),
          {:array, :string}
        )
    })
  end

  @doc """
  Folds read-time state into a node, or into a fact's loaded subject and
  object, and writes nothing: no fact, no change, no history.

    * A pull request node gets `live`: its state from the newest PR watch
      on it (`Ontic.PrWatcher`), checks, review, mergeable and the time it
      was checked, with a one-line summary. CI and review flip often, so
      they stay out of facts, where each flip would be a change, a conflict
      and an Undo.
    * A person node gets `accounts`: the accounts linked to it
      (`Ontic.People.link_account/3`), by system and id.

  A work view (`as: {:agent, :work}`, the default) reads only work watches.
  Any other node passes through as it is.
  """
  @spec with_live(Node.t() | Fact.t() | nil, keyword()) :: Node.t() | Fact.t() | nil
  def with_live(node_or_fact, opts \\ [])

  def with_live(%Fact{} = fact, opts) do
    %{
      fact
      | subject: loaded_live(fact.subject, opts),
        object_node: loaded_live(fact.object_node, opts)
    }
  end

  def with_live(%Node{kind_key: "pull_request"} = node, opts),
    do: %{node | live: pr_live(node, scope(opts))}

  def with_live(%Node{kind_key: "person", id: id} = node, _opts),
    do: %{node | accounts: Enum.map(People.accounts_for(id), &People.handle/1)}

  def with_live(other, _opts), do: other

  defp loaded_live(%Node{} = node, opts), do: with_live(node, opts)
  defp loaded_live(other, _opts), do: other

  defp pr_live(node, scope) do
    with {slug, number} <- pr_ref(node),
         %Watch{} = watch <- pr_watch(slug, number, scope) do
      state = if watch.status in [:merged, :closed], do: watch.status, else: :open

      %{
        pr: "#{watch.repo_slug}##{number}",
        state: state,
        checks: watch.checks_state,
        review: watch.review_state,
        mergeable: watch.mergeable,
        summary:
          PrWatcher.summary(%{
            state: state,
            checks: watch.checks_state,
            review: watch.review_state,
            mergeable: watch.mergeable
          }),
        checked_at: watch.last_checked_at
      }
    else
      _none -> nil
    end
  end

  @github_pr ~r{github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)}
  @slug_pr ~r{^([\w.-]+/[\w.-]+)#(\d+)$}

  # A pull request node names its PR by URL in its props, by repo and number
  # in its props, or by an "owner/repo#12" or URL name.
  defp pr_ref(%Node{props: props, name: name}) do
    props = props || %{}

    cond do
      is_binary(props["url"]) and Regex.match?(@github_pr, props["url"]) ->
        [_, slug, n] = Regex.run(@github_pr, props["url"])
        {slug, String.to_integer(n)}

      is_binary(props["repo"]) and props["number"] != nil ->
        case Integer.parse(to_string(props["number"])) do
          {n, ""} -> {props["repo"], n}
          _ -> nil
        end

      match = Regex.run(@slug_pr, String.trim(name)) || Regex.run(@github_pr, name) ->
        [_, slug, n] = match
        {slug, String.to_integer(n)}

      true ->
        nil
    end
  end

  # The active watch first, else the newest one.
  defp pr_watch(slug, number, scope) do
    query =
      from w in Watch,
        where: fragment("lower(?)", w.repo_slug) == ^String.downcase(slug),
        where: w.pr_number == ^number,
        order_by: [desc: fragment("? = 'active'", w.status), desc: w.updated_at],
        limit: 1

    query =
      case scope do
        %{personal: false} -> from w in query, where: w.domain == :work
        _scope -> query
      end

    Repo.one(query)
  end

  @doc """
  Returns the `MapSet` of fact IDs among `fact_ids` that have at least one
  visible non-turn origin source and whose visible origins are all gone.

  Uses one batched `WHERE fs.fact_id = ANY($1)` join instead of a correlated
  subquery per fact row.
  """
  @spec missing_origins_for([Ecto.UUID.t()], boolean()) :: MapSet.t(Ecto.UUID.t())
  def missing_origins_for(fact_ids, personal? \\ true)
  def missing_origins_for([], _personal?), do: MapSet.new()

  def missing_origins_for(fact_ids, personal?) when is_list(fact_ids) and is_boolean(personal?) do
    ids = Enum.uniq(fact_ids)

    query =
      if personal? do
        from fs in FactSource,
          join: s in Source,
          on: s.id == fs.source_id,
          where: fs.fact_id in ^ids,
          where: s.kind != :harness_turn,
          group_by: fs.fact_id,
          having: count(s.id) == count(s.gone_at),
          select: fs.fact_id
      else
        from fs in FactSource,
          join: s in Source,
          on: s.id == fs.source_id,
          join: p in Project,
          on: p.id == s.project_id,
          where: fs.fact_id in ^ids,
          where: s.kind != :harness_turn and p.domain == :work,
          group_by: fs.fact_id,
          having: count(s.id) == count(s.gone_at),
          select: fs.fact_id
      end

    query |> Repo.all() |> MapSet.new()
  end

  @doc """
  Sets `:source_gone` on a list of `%Fact{}` structs (or a single `%Fact{}`)
  using one batched `missing_origins_for/2` query.
  """
  @spec attach_source_gone([Fact.t()] | Fact.t() | nil, boolean() | keyword()) ::
          [Fact.t()] | Fact.t() | nil
  def attach_source_gone(facts, personal_or_opts \\ true)
  def attach_source_gone(nil, _personal_or_opts), do: nil
  def attach_source_gone([], _personal_or_opts), do: []

  def attach_source_gone(facts, opts) when is_list(opts) do
    personal? =
      if Keyword.has_key?(opts, :personal),
        do: Keyword.get(opts, :personal),
        else: scope(opts).personal

    attach_source_gone(facts, personal?)
  end

  def attach_source_gone(%Fact{} = fact, personal?) when is_boolean(personal?) do
    [updated] = attach_source_gone([fact], personal?)
    updated
  end

  def attach_source_gone(facts, personal?) when is_list(facts) and is_boolean(personal?) do
    gone = facts |> Enum.map(& &1.id) |> missing_origins_for(personal?)
    Enum.map(facts, &Map.put(&1, :source_gone, MapSet.member?(gone, &1.id)))
  end

  @doc """
  Counts standing facts referencing each node ID in `node_ids` (as subject or
  distinct object) in a single SQL `GROUP BY` query.

  Options:
    * `:domain` — optional domain filter (`:work`, `:personal`, `"work"`, `"personal"`)
    * `:project_id` — optional project UUID filter (or `"global"` for `project_id IS NULL`)
  """
  @spec standing_fact_counts_for_nodes([Ecto.UUID.t()], keyword()) ::
          %{Ecto.UUID.t() => non_neg_integer()}
  def standing_fact_counts_for_nodes(node_ids, opts \\ [])
  def standing_fact_counts_for_nodes([], _opts), do: %{}

  def standing_fact_counts_for_nodes(node_ids, opts) when is_list(node_ids) do
    ids = Enum.uniq(node_ids)

    subjects =
      from(f in Fact,
        as: :fact,
        join: s in Node,
        as: :subject,
        on: s.id == f.subject_id,
        left_join: p in Project,
        as: :project,
        on: p.id == f.project_id,
        where:
          is_nil(f.retired_at) and f.status != :replaced and
            f.subject_id in ^ids,
        select: %{node_id: f.subject_id, fact_id: f.id}
      )
      |> filter_count_scope(opts)

    objects =
      from(f in Fact,
        as: :fact,
        join: s in Node,
        as: :subject,
        on: s.id == f.subject_id,
        left_join: p in Project,
        as: :project,
        on: p.id == f.project_id,
        where:
          is_nil(f.retired_at) and f.status != :replaced and
            f.object_node_id in ^ids and
            f.object_node_id != f.subject_id,
        select: %{node_id: f.object_node_id, fact_id: f.id}
      )
      |> filter_count_scope(opts)

    from(u in subquery(union_all(subjects, ^objects)),
      group_by: u.node_id,
      select: {u.node_id, count(u.fact_id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Aggregates standing decision counts in SQL (`GROUP BY`) without loading fact
  rows into Elixir.

  Returns `%{total:, by_review: %{}, by_status: %{}, by_project: %{}}`.
  Options: `:domain`, `:project_id`.
  """
  @spec decision_counts(keyword()) :: %{
          total: non_neg_integer(),
          by_review: %{atom() => non_neg_integer()},
          by_status: %{atom() => non_neg_integer()},
          by_project: %{(Ecto.UUID.t() | nil) => non_neg_integer()}
        }
  def decision_counts(opts \\ []) do
    rows =
      from(f in Fact,
        as: :fact,
        join: s in Node,
        as: :subject,
        on: s.id == f.subject_id,
        left_join: p in Project,
        as: :project,
        on: p.id == f.project_id,
        where:
          is_nil(f.retired_at) and is_nil(s.retired_at) and f.status != :replaced and
            s.kind_key == "decision",
        group_by: [f.project_id, f.review, f.status],
        select: {f.project_id, f.review, f.status, count(f.id)}
      )
      |> filter_count_scope(opts)
      |> Repo.all()

    Enum.reduce(
      rows,
      %{total: 0, by_review: %{}, by_status: %{}, by_project: %{}},
      fn {project_id, review, status, n}, acc ->
        %{
          total: acc.total + n,
          by_review: Map.update(acc.by_review, review, n, &(&1 + n)),
          by_status: Map.update(acc.by_status, status, n, &(&1 + n)),
          by_project: Map.update(acc.by_project, project_id, n, &(&1 + n))
        }
      end
    )
  end

  @doc """
  Aggregates active person node counts in SQL (`GROUP BY`) without loading node
  or fact rows into Elixir.

  Returns `%{total:, by_domain: %{}, by_project: %{}}`.
  Options: `:domain`, `:project_id`.
  """
  @spec people_counts(keyword()) :: %{
          total: non_neg_integer(),
          by_domain: %{atom() => non_neg_integer()},
          by_project: %{(Ecto.UUID.t() | nil) => non_neg_integer()}
        }
  def people_counts(opts \\ []) do
    rows =
      from(n in Node,
        as: :node,
        left_join: p in Project,
        as: :project,
        on: p.id == n.project_id,
        where: n.kind_key == "person" and is_nil(n.retired_at),
        group_by: [n.domain, n.project_id],
        select: {n.domain, n.project_id, count(n.id)}
      )
      |> filter_node_count_scope(opts)
      |> Repo.all()

    Enum.reduce(rows, %{total: 0, by_domain: %{}, by_project: %{}}, fn {domain, project_id, n},
                                                                       acc ->
      %{
        total: acc.total + n,
        by_domain: Map.update(acc.by_domain, domain, n, &(&1 + n)),
        by_project: Map.update(acc.by_project, project_id, n, &(&1 + n))
      }
    end)
  end

  @doc """
  Returns top-level tab counts for `/memory` (`facts`, `decisions`, `people`)
  via two SQL aggregate queries instead of loading rows into Elixir.

  Options: `:domain`, `:project_id`.
  """
  @spec memory_tab_counts(keyword()) :: %{
          facts: non_neg_integer(),
          decisions: non_neg_integer(),
          people: non_neg_integer()
        }
  def memory_tab_counts(opts \\ []) do
    fact_query =
      from(f in Fact,
        as: :fact,
        join: s in Node,
        as: :subject,
        on: s.id == f.subject_id,
        left_join: p in Project,
        as: :project,
        on: p.id == f.project_id,
        where: is_nil(f.retired_at) and is_nil(s.retired_at) and f.status != :replaced,
        select: {count(f.id), filter(count(f.id), s.kind_key == "decision")}
      )
      |> filter_count_scope(opts)

    people_query =
      from(n in Node,
        as: :node,
        left_join: p in Project,
        as: :project,
        on: p.id == n.project_id,
        where: n.kind_key == "person" and is_nil(n.retired_at),
        select: count(n.id)
      )
      |> filter_node_count_scope(opts)

    {{facts_count, decisions_count}, people_count} =
      Repo.read_many([
        fn -> Repo.one(fact_query) || {0, 0} end,
        fn -> Repo.one(people_query) || 0 end
      ])

    %{
      facts: facts_count,
      decisions: decisions_count,
      people: people_count
    }
  end

  defp filter_count_scope(query, opts) do
    query
    |> then(fn q ->
      case domain_atom(opts[:domain]) do
        d when d in [nil, ""] ->
          q

        d ->
          where(q, [subject: s, project: p], coalesce(p.domain, s.domain) == type(^d, s.domain))
      end
    end)
    |> then(fn q ->
      case opts[:project_id] do
        nil -> q
        "" -> q
        "global" -> where(q, [fact: f], is_nil(f.project_id))
        id -> where(q, [fact: f], f.project_id == ^id)
      end
    end)
  end

  defp filter_node_count_scope(query, opts) do
    query
    |> then(fn q ->
      case domain_atom(opts[:domain]) do
        d when d in [nil, ""] -> q
        d -> where(q, [node: n, project: p], coalesce(p.domain, n.domain) == type(^d, n.domain))
      end
    end)
    |> then(fn q ->
      case opts[:project_id] do
        nil -> q
        "" -> q
        "global" -> where(q, [node: n], is_nil(n.project_id))
        id -> where(q, [node: n], n.project_id == ^id)
      end
    end)
  end

  @doc """
  The facts about a node, as subject or object, newest first, with
  `subject` and `object_node` loaded and `source_gone` set. Replaced facts
  are listed with status replaced; retired ones only for `as: :owner`.
  With `valid_at:` (a `DateTime`), only the facts true in the world at that
  time. With `as_of:` (a `DateTime`), the facts as Ontic held them then
  (`search/2` says how).
  """
  @spec facts_for(String.t(), keyword()) :: [Fact.t()]
  def facts_for(node_id, opts \\ []) do
    scope = scope(opts)

    case node_visible(node_id, scope) do
      nil ->
        []

      node ->
        from([fact: f] in visible_facts(scope, opts[:as_of]),
          where: f.subject_id == ^node.id or f.object_node_id == ^node.id,
          order_by: [desc: f.inserted_at],
          preload: [:subject, :object_node]
        )
        |> at_time(opts[:valid_at])
        |> Repo.all()
        |> attach_source_gone(scope.personal)
    end
  end

  @doc """
  Narrows a query of facts, with their `:subject` and `:object` things, to what a link for
  `domain` alone may see: facts of its projects about things of that domain. None without a
  project, and none about a thing that belongs to a project of the other domain. Without a
  `domain` the query stays as it is.

  `{:opened, domain}` is a link that gets all of the projects the owner opened to it
  (`Ontic.Projects.Shared`). It also sees the facts of those, but none about a thing of a project
  that stays closed, or about an artifact that one made too.
  """
  @spec of_domain(Ecto.Queryable.t(), :work | :personal | nil | {:opened, :work | :personal}) ::
          Ecto.Queryable.t()
  def of_domain(query, nil), do: query

  def of_domain(query, {:opened, domain}) do
    opened = Map.keys(Ontic.Projects.Shared.with_link(domain).projects)
    open = from p in Ontic.Projects.Project, where: p.domain == ^domain, select: p.id

    seen =
      from p in Ontic.Projects.Project,
        where: p.domain == ^domain or p.id in ^opened,
        select: p.id

    kept = Ontic.Artifacts.made_outside(seen)

    from [fact: f, subject: s, object: o] in query,
      where:
        f.project_id in ^opened or
          (f.project_id in subquery(open) and s.domain == ^domain and
             (is_nil(o.id) or o.domain == ^domain)),
      where: is_nil(s.project_id) or s.project_id in subquery(seen),
      where: is_nil(o.project_id) or o.project_id in subquery(seen),
      where:
        f.project_id not in ^opened or
          (s.id not in subquery(kept) and (is_nil(o.id) or o.id not in subquery(kept)))
  end

  def of_domain(query, domain) do
    open = from p in Ontic.Projects.Project, where: p.domain == ^domain, select: p.id
    shut = from p in Ontic.Projects.Project, where: p.domain != ^domain, select: p.id

    from [fact: f, subject: s, object: o] in query,
      where: f.project_id in subquery(open) and s.domain == ^domain,
      where: is_nil(o.id) or o.domain == ^domain,
      where: is_nil(s.project_id) or s.project_id not in subquery(shut),
      where: is_nil(o.project_id) or o.project_id not in subquery(shut)
  end

  @doc "Project history includes retired rows within the project's visibility boundary."
  def project_history_query(domain), do: visible_facts(project_scope(domain))

  defp project_scope(domain), do: %{scope(as: {:agent, domain}) | retired: true}

  def project_explain(ref, domain), do: explain_scoped(ref, project_scope(domain))

  @truth_limit 50
  def truth_limit, do: @truth_limit

  @doc """
  Latest 50 standing project statements at the given transaction time. `only` is the one domain
  of a link, for what such a link may see (`of_domain/2`).
  """
  def project_truth(%Project{} = project, at, only \\ nil) do
    ids = Ontic.Projects.node_ids(project)
    scope = scope(as: {:agent, project.domain})

    from(
      [fact: f, subject: s, object: o] in visible_facts(scope, at),
      where: f.project_id == ^project.id or f.subject_id in ^ids or f.object_node_id in ^ids,
      where: f.status != :replaced,
      order_by: [desc: f.inserted_at, asc: f.ref],
      limit: @truth_limit,
      preload: [subject: s, object_node: o]
    )
    |> of_domain(only)
    |> Repo.all()
    |> then(fn facts ->
      if at do
        facts
      else
        attach_truth_flags(facts, scope.personal)
      end
    end)
  end

  defp attach_truth_flags([], _personal?), do: []

  defp attach_truth_flags(facts, personal?) do
    ids = Enum.map(facts, & &1.id)

    standing_ids =
      for f <- facts,
          is_nil(Map.get(f, :retired_at)) and Map.get(f, :status) != :replaced,
          do: f.id

    {gone, review} =
      Repo.read_many([
        fn -> missing_origins_for(ids, personal?) end,
        fn -> needs_review_for(standing_ids) end
      ])

    Enum.map(facts, fn fact ->
      fact
      |> Map.put(:source_gone, MapSet.member?(gone, fact.id))
      |> Map.put(:needs_review, MapSet.member?(review, fact.id))
    end)
  end

  @doc """
  A fact with its sources and excerpts, what replaced it, its open
  conflict and the premises that make it need review:
  `{:ok, %{fact:, sources:, replaced_by:, conflict:, changed_premises:}}`.
  A conflict shows only when `as:` may see the other fact too. A ref that fails its
  check, or a fact `as:` may not see, answers `{:error, :unknown_fact}`.
  """
  @spec explain(String.t(), keyword()) :: {:ok, map()} | {:error, :unknown_fact}
  def explain(id_or_ref, opts \\ []) do
    explain_scoped(id_or_ref, scope(opts))
  end

  defp explain_scoped(id_or_ref, scope) do
    with {:ok, fact} <- explain_fact(id_or_ref, scope) do
      domain = if scope.personal, do: :personal, else: :work

      sources =
        from(s in visible_sources(domain),
          join: fs in FactSource,
          on: s.id == fs.source_id,
          where: fs.fact_id == ^fact.id,
          order_by: [asc: fs.inserted_at],
          select: %{source: s, excerpt: fs.excerpt, gone: boolean(not is_nil(s.gone_at))}
        )
        |> Repo.all()

      replaced_by =
        with id when is_binary(id) <- fact.replaced_by_id,
             {:ok, by} <- fetch_fact(id, scope) do
          by
        else
          _ -> nil
        end

      {conflict, peer} = explain_conflict(fact, scope)

      {:ok,
       %{
         fact: fact,
         sources: sources,
         replaced_by: replaced_by,
         conflict: conflict,
         conflict_peer: peer,
         changed_premises: changed_premises(fact, scope)
       }}
    end
  end

  # The premises that make a fact need review: those of its unsettled
  # derivations that no longer stand, as the view may see them.
  defp changed_premises(%Fact{needs_review: true, id: id}, scope) do
    from([fact: f, subject: s, object: o] in visible_facts(scope),
      join: d in subquery(Derivation.unsettled_changed([id])),
      on: d.premise_fact_id == f.id,
      order_by: [asc: f.ref],
      preload: [subject: s, object_node: o]
    )
    |> Repo.all()
  end

  defp changed_premises(_fact, _scope), do: []

  defp explain_fact(id_or_ref, scope) when is_binary(id_or_ref) do
    case fact_key(id_or_ref) do
      {key, value} ->
        from([fact: f, subject: s, object: o] in visible_facts(scope),
          where: field(f, ^key) == ^value,
          preload: [subject: s, object_node: o]
        )
        |> with_review(scope)
        |> Repo.one()
        |> attach_source_gone(scope.personal)
        |> case do
          nil -> {:error, :unknown_fact}
          fact -> {:ok, fact}
        end

      nil ->
        {:error, :unknown_fact}
    end
  end

  defp explain_fact(_ref, _scope), do: {:error, :unknown_fact}

  defp explain_conflict(%Fact{status: status}, _scope) when status != :conflict, do: {nil, nil}

  defp explain_conflict(%Fact{id: id}, scope) do
    from([fact: f, subject: s, object: o] in visible_facts(scope),
      join: c in Conflict,
      on:
        (c.fact_a_id == ^id and c.fact_b_id == f.id) or
          (c.fact_b_id == ^id and c.fact_a_id == f.id),
      where: c.status == :open,
      order_by: [desc: c.inserted_at],
      limit: 1,
      select: {c, f, s, o}
    )
    |> Repo.one()
    |> case do
      {conflict, fact, subject, object} ->
        {conflict, %{fact | subject: subject, object_node: object}}

      nil ->
        {nil, nil}
    end
  end

  @doc """
  A node's links, as at most 12 entries: `%{node:, predicate:, direction:
  :out | :in, ref:}` per link, ordered by when the link was recorded. Past
  12, whole kinds fold into one `%{fold: kind, count: n}` entry each,
  largest kind first, until the entries fit; the items plus the folded
  counts always equal the links. Replaced and retired links are left out.

  Options narrow the links: `:predicate`, `:kind` (the other node's kind),
  `:direction` (`:out`, `:in` or `:both`, the default), `:valid_at` (the
  links true in the world at that time), `:as_of` (the links as Ontic held
  them then, as `search/2` reads it), `:include_history` (replaced links
  too, and retired ones where `as:` sees them), `:only` (the links that a link
  for that one domain may see, `of_domain/2`) and `:limit`, the entry cap
  (12, at most 500).

  `:depth` is 1, the default, or 2 (ontic.ontology.req.neighbors_two_hops).
  At 2, the links of the nodes one hop away follow the direct ones, each
  `%{node:, predicate:, direction:, ref:, hop: 2, via: node}` with its
  direction from `via`, under the same filters and their own cap, folding
  past it as `%{fold: kind, count: n, hop: 2}`. A second hop starts only
  from a node a link `as:` may read reaches, so a work view never passes
  through a personal node. Links back to the node itself are first-hop
  links and never repeat.
  """
  @spec neighbors(String.t(), keyword()) :: [map()]
  def neighbors(node_id, opts \\ []) do
    scope = scope(opts)

    cap =
      case opts[:limit] do
        n when is_integer(n) -> n |> max(1) |> min(@neighbor_max)
        _ -> @neighbor_cap
      end

    case Ecto.UUID.cast(node_id) do
      {:ok, id} ->
        first = neighbor_links([id], [], scope, cap, opts)

        if Keyword.get(opts, :depth, 1) == 2,
          do: first ++ second_hop(id, scope, cap, opts),
          else: first

      :error ->
        []
    end
  end

  defp second_hop(id, scope, cap, opts) do
    frontier =
      from(r in subquery(link_rows([id], [], scope, opts)), distinct: true, select: r.peer)
      |> Repo.all()

    case frontier do
      [] ->
        []

      ids ->
        for entry <- neighbor_links(ids, [id], scope, cap, opts),
            do: Map.put(entry, :hop, 2)
    end
  end

  # The links of `origins`, past the ones touching `away`, ranked per kind
  # of the node at their other end. `via` is the origin a link leaves from.
  defp link_rows(origins, away, scope, opts) do
    direction = Keyword.get(opts, :direction, :both)
    # Whether a link leaves from an origin: its subject is one, unless the
    # read asks for incoming links only.
    out? = direction != :in

    kind =
      dynamic(
        [fact: f, subject: s, object: o],
        fragment(
          "CASE WHEN ? THEN ? ELSE ? END",
          ^out? and f.subject_id in ^origins,
          o.kind_key,
          s.kind_key
        )
      )

    order = [asc: dynamic([fact: f], f.inserted_at), asc: dynamic([fact: f], f.ref)]

    from([fact: f] in of_domain(visible_facts(scope, opts[:as_of]), opts[:only]),
      where: not is_nil(f.object_node_id),
      where: ^link_direction(origins, direction),
      where: f.subject_id not in ^away and f.object_node_id not in ^away,
      windows: [
        kind: [partition_by: ^kind],
        ranked: [partition_by: ^kind, order_by: ^order]
      ],
      select: %{
        peer:
          type(
            fragment(
              "CASE WHEN ? THEN ? ELSE ? END",
              ^out? and f.subject_id in ^origins,
              f.object_node_id,
              f.subject_id
            ),
            f.subject_id
          ),
        via:
          type(
            fragment(
              "CASE WHEN ? THEN ? ELSE ? END",
              ^out? and f.subject_id in ^origins,
              f.subject_id,
              f.object_node_id
            ),
            f.subject_id
          ),
        outgoing: boolean(^out? and f.subject_id in ^origins),
        predicate: f.predicate,
        ref: f.ref,
        at: f.inserted_at,
        place: over(row_number(), :ranked),
        total: over(count(f.id), :kind)
      }
    )
    |> history(opts)
    |> filter_by(:predicate, opts[:predicate])
    |> then(&if(opts[:kind], do: where(&1, ^dynamic([], ^kind == ^opts[:kind])), else: &1))
  end

  defp neighbor_links(origins, away, scope, cap, opts) do
    second? = away != []

    {entries, totals} =
      from(r in subquery(link_rows(origins, away, scope, opts)),
        join: n in Node,
        on: n.id == r.peer,
        join: v in Node,
        on: v.id == r.via,
        where: r.place <= ^cap,
        order_by: [asc: r.at, asc: r.ref],
        select: {n, v, r.predicate, r.outgoing, r.ref, r.total}
      )
      |> Repo.all()
      |> Enum.map_reduce(%{}, fn {node, via, predicate, outgoing, ref, total}, totals ->
        entry = %{
          node: node,
          predicate: predicate,
          direction: if(outgoing, do: :out, else: :in),
          ref: ref
        }

        entry = if second?, do: Map.put(entry, :via, via), else: entry
        {entry, Map.put(totals, node.kind_key, total)}
      end)

    fold(entries, totals, cap)
  end

  defp link_direction(origins, :out),
    do: dynamic([fact: f], f.subject_id in ^origins)

  defp link_direction(origins, :in),
    do: dynamic([fact: f], f.object_node_id in ^origins)

  defp link_direction(origins, _both) do
    dynamic([fact: f], f.subject_id in ^origins or f.object_node_id in ^origins)
  end

  # Fold whole kinds using their full counts, including rows past the SQL cap.
  defp fold(entries, totals, cap) do
    count = Enum.sum(Map.values(totals))
    kinds = Enum.sort_by(totals, fn {kind, total} -> {-total, kind} end)

    {folds, _size} =
      Enum.reduce_while(kinds, {[], count}, fn
        _kind, {_folds, size} = acc when size <= cap -> {:halt, acc}
        {kind, n}, {folds, size} -> {:cont, {[%{fold: kind, count: n} | folds], size - n + 1}}
      end)

    folded = MapSet.new(folds, & &1.fold)
    kept = Enum.reject(entries, &MapSet.member?(folded, &1.node.kind_key))
    folds = Enum.reverse(folds)

    if length(kept) + length(folds) <= cap do
      kept ++ folds
    else
      {big, small} = Enum.split(folds, cap - length(kept) - 1)
      kept ++ big ++ [%{fold: :other, count: small |> Enum.map(& &1.count) |> Enum.sum()}]
    end
  end

  @doc """
  Nodes and facts matching `q` across the graph: by whole words (tsvector)
  in a node's name and aliases, a fact's value, the names of the nodes it
  links, or an excerpt it cites, or by near spellings (pg_trgm word
  similarity) of a name or value. Closest first. A blank `q` with filters
  lists by the filters alone, newest first.

  Returns `%{nodes: [...], facts: [...], more: %{nodes: n, facts: n}}`, at
  most `:limit` (20, at most 500) of each, with how many more matched. Facts
  that were replaced or retired are left out unless `include_history: true`,
  `valid_at:` or a `status:` filter asks for them.

  Filters: `:kind` (a node's kind, a fact's subject's), `:domain`,
  `:project_id`, and for facts only `:predicate`, `:status` and `:subject`
  (a node id). A fact-only filter leaves nodes empty, and so does
  `:facts_only`, for a caller that wants no nodes. `:valid_at` (a
  `DateTime`) keeps the facts true in the world at that time.

  `:as_of` (a `DateTime`, ontic.ontology.req.as_of_transaction_time) reads
  the facts as Ontic held them at that time, beside `:valid_at`'s world
  time: only facts recorded by then, each with the status, review, world
  time and retirement it had then, taken from the old values of its first
  ledger update after that time (`change_rows`), or its row as it is when
  nothing updated it since. A fact the owner corrected never reaches an
  agent, whatever it was then, and nodes keep their domains as they are
  now, so the work view never widens.
  """
  @spec search(String.t() | nil, keyword()) :: %{
          nodes: [Node.t()],
          facts: [Fact.t()],
          more: %{nodes: non_neg_integer(), facts: non_neg_integer()}
        }
  def search(q, opts \\ []) do
    scope = scope(opts)

    limit =
      case opts[:limit] do
        n when is_integer(n) -> n |> max(1) |> min(@search_max)
        _ -> @search_limit
      end

    q = String.trim(q || "")

    {nodes, more_nodes} =
      if Enum.any?([:predicate, :status, :subject, :facts_only], &opts[&1]),
        do: {[], 0},
        else: node_page(node_matches(scope, opts), q, limit)

    {facts, more_facts} = fact_page(fact_matches(scope, opts), q, scope, limit)
    facts = attach_source_gone(facts, scope.personal)

    %{nodes: nodes, facts: facts, more: %{nodes: more_nodes, facts: more_facts}}
  end

  # One page of `query` and how many more rows match past it.
  defp page(query, limit, prepare \\ & &1) do
    rows = query |> limit(^limit) |> prepare.() |> Repo.all()

    more =
      if length(rows) < limit,
        do: 0,
        else: Repo.aggregate(exclude(query, :order_by), :count) - limit

    {rows, more}
  end

  defp node_page(query, "", limit),
    do: query |> order_by([node: n], desc: n.inserted_at) |> page(limit)

  defp node_page(query, q, limit), do: matching_nodes(query, q, limit)

  defp fact_page(query, "", _scope, limit),
    do:
      query |> order_by([fact: f], desc: f.inserted_at, asc: f.ref) |> page(limit, &with_nodes/1)

  defp fact_page(query, q, scope, limit), do: matching_facts(query, q, scope, limit)

  if @db == :sqlite do
    alias Ontic.Search.Sqlite

    defp matching_nodes(query, q, limit), do: Sqlite.nodes(query, q, limit)

    # A Work search can match excerpts only through an explicit Work project.
    defp matching_facts(query, q, scope, limit) do
      sources = visible_sources(if scope.personal, do: :personal, else: :work)
      Sqlite.facts(query, q, limit, sources, &with_nodes/1)
    end
  else
    defp matching_nodes(query, q, limit), do: page(node_text(query, q), limit)

    defp matching_facts(query, q, scope, limit),
      do: page(fact_text(query, q, scope), limit, &with_nodes/1)

    defp node_text(query, q) do
      key = Node.normalize(q)
      like = like(key)

      from [node: n] in query,
        where:
          fragment(
            "to_tsvector('simple', ontic_node_search_text(?, ?)) @@ plainto_tsquery('simple', ?)",
            n.name,
            n.alias_keys,
            ^q
          ) or fragment("? <% ?", ^key, n.name_key) or ilike(n.name_key, ^like) or
            fragment("EXISTS (SELECT 1 FROM unnest(?) a WHERE a LIKE ?)", n.alias_keys, ^like),
        order_by: [
          desc: fragment("word_similarity(?, ?)", ^key, n.name_key),
          desc: n.inserted_at
        ]
    end

    defp fact_text(query, q, scope) do
      key = Node.normalize(q)
      like = like(key)

      words =
        dynamic(
          [fact: f, subject: s, object: o],
          fragment(
            "to_tsvector('simple', coalesce(?, '')) @@ plainto_tsquery('simple', ?)",
            f.value_text,
            ^q
          ) or fragment("? <% ?", ^key, f.value_text) or ilike(f.value_text, ^like) or
            fragment(
              "to_tsvector('simple', ontic_node_search_text(?, ?)) @@ plainto_tsquery('simple', ?)",
              s.name,
              s.alias_keys,
              ^q
            ) or
            fragment(
              "to_tsvector('simple', ontic_node_search_text(?, ?)) @@ plainto_tsquery('simple', ?)",
              o.name,
              o.alias_keys,
              ^q
            )
        )

      from [fact: f] in query,
        where: ^dynamic(^words or ^cited_excerpt(q, scope)),
        order_by: [
          desc: fragment("word_similarity(?, coalesce(?, ''))", ^key, f.value_text),
          desc: f.inserted_at,
          asc: f.ref
        ]
    end

    # A Work search can match excerpts only through an explicit Work project.
    defp cited_excerpt(q, scope) do
      dynamic(
        [fact: f],
        fragment(
          """
          EXISTS (SELECT 1 FROM fact_sources fs
            JOIN sources so ON so.id = fs.source_id
            LEFT JOIN projects sp ON sp.id = so.project_id
            WHERE fs.fact_id = ?
              AND to_tsvector('simple', coalesce(fs.excerpt, '')) @@ plainto_tsquery('simple', ?)
              AND (? OR sp.domain = 'work'))
          """,
          f.id,
          ^q,
          ^scope.personal
        )
      )
    end

    defp like(key), do: "%" <> String.replace(key, ~w(\\ % _), &("\\" <> &1)) <> "%"
  end

  defp with_nodes(query), do: preload(query, [:subject, :object_node])

  defp node_matches(scope, opts) do
    visible_nodes(scope)
    |> filter_by(:kind_key, opts[:kind])
    |> filter_by(:domain, domain_atom(opts[:domain]))
    |> filter_by(:project_id, opts[:project_id])
  end

  defp fact_matches(scope, opts) do
    visible_facts(scope, opts[:as_of])
    |> fact_history(opts)
    |> filter_by(:predicate, opts[:predicate])
    |> filter_by(:status, status_atom(opts[:status]))
    |> filter_by(:subject_id, opts[:subject])
    |> filter_by(:project_id, opts[:project_id])
    |> among(opts[:ids])
    |> filter_subject(:kind_key, opts[:kind])
    |> filter_subject(:domain, domain_atom(opts[:domain]))
  end

  # A status filter or a time asks for replaced facts, so neither leaves
  # them out.
  defp fact_history(query, opts) do
    if opts[:status] || opts[:valid_at],
      do: at_time(query, opts[:valid_at]),
      else: history(query, opts)
  end

  # Standing facts only, unless the caller asks for history.
  defp history(query, opts) do
    cond do
      opts[:valid_at] -> at_time(query, opts[:valid_at])
      opts[:include_history] -> query
      true -> where(query, [fact: f], f.status != :replaced and is_nil(f.retired_at))
    end
  end

  # The facts true in the world at `at`, as their own valid_from and
  # valid_to say: a fact still standing, or one a later value superseded.
  # A fact that lost a conflict, or was retracted, overridden, combined,
  # merged, corrected or undone records a change of belief, not of the
  # world, so no snapshot holds it. No valid_from reads as always.
  defp at_time(query, nil), do: query

  defp at_time(query, %DateTime{} = at) do
    where(
      query,
      [fact: f],
      is_nil(f.retired_at) and (is_nil(f.end_reason) or f.end_reason == :superseded) and
        (is_nil(f.valid_from) or f.valid_from <= ^at) and (is_nil(f.valid_to) or f.valid_to > ^at)
    )
  end

  defp among(query, nil), do: query
  defp among(query, ids), do: where(query, [fact: f], f.id in ^ids)

  defp filter_by(query, _field, nil), do: query
  defp filter_by(query, field, value), do: where(query, [x], field(x, ^field) == ^value)

  defp filter_subject(query, _field, nil), do: query

  defp filter_subject(query, field, value),
    do: where(query, [subject: s], field(s, ^field) == ^value)

  defp status_atom(status) when status in [:current, :replaced, :conflict], do: status

  defp status_atom(status) when status in ["current", "replaced", "conflict"],
    do: String.to_existing_atom(status)

  defp status_atom(_status), do: nil

  ## Scoped queries

  defp scope(opts) do
    case Keyword.get(opts, :as, {:agent, :work}) do
      :owner -> %{retired: true, personal: true}
      {:agent, :personal} -> %{retired: false, personal: true}
      {:agent, :work} -> %{retired: false, personal: false, shared: []}
      {:agent, :work, id} -> %{retired: false, personal: false, shared: [id]}
    end
  end

  defp visible_nodes(scope) do
    from(n in Node, as: :node, left_join: np in Project, on: np.id == n.project_id)
    |> then(&if(scope.retired, do: &1, else: where(&1, [n], is_nil(n.retired_at))))
    |> then(
      &if(scope.personal,
        do: &1,
        else: where(&1, ^Ontic.Tools.Visible.work_node(scope.shared))
      )
    )
  end

  defp node_visible(node_id, scope) do
    case Ecto.UUID.cast(node_id) do
      {:ok, id} -> Repo.one(from n in visible_nodes(scope), where: n.id == ^id)
      :error -> nil
    end
  end

  defp visible_facts(scope, as_of \\ nil) do
    query =
      from f in fact_rows(scope, as_of),
        as: :fact,
        join: s in Node,
        as: :subject,
        on: s.id == f.subject_id,
        left_join: o in Node,
        as: :object,
        on: o.id == f.object_node_id,
        left_join: p in Project,
        as: :project,
        on: p.id == f.project_id,
        left_join: sp in Project,
        as: :subject_project,
        on: sp.id == s.project_id,
        left_join: op in Project,
        as: :object_project,
        on: op.id == o.project_id

    query =
      cond do
        scope.retired ->
          query

        as_of ->
          where(
            query,
            [fact: f, subject: s, object: o],
            is_nil(f.retired_at) and (is_nil(s.retired_at) or s.retired_at > ^as_of) and
              (is_nil(o.retired_at) or o.retired_at > ^as_of)
          )

        true ->
          where(
            query,
            [fact: f, subject: s, object: o],
            is_nil(f.retired_at) and is_nil(s.retired_at) and is_nil(o.retired_at)
          )
      end

    if scope.personal,
      do: query,
      else: where(query, ^Ontic.Tools.Visible.work_fact(scope.shared))
  end

  # Ecto fragments need literal SQL, so each old-value column reads through
  # one of these two macros.
  defmacrop then_text(h, current, key) do
    quote do
      fragment(
        "CASE WHEN ? IS NULL THEN ? ELSE ?->>? END",
        unquote(h).row_id,
        unquote(current),
        unquote(h).old,
        unquote(key)
      )
    end
  end

  defmacrop then_time(h, current, key) do
    quote do
      fragment(
        "CASE WHEN ? IS NULL THEN ? ELSE ? END",
        unquote(h).row_id,
        unquote(current),
        type(fragment("(?->>?)", unquote(h).old, unquote(key)), :utc_datetime_usec)
      )
    end
  end

  # The fact rows as Ontic held them at `as_of`: the facts recorded by then,
  # each with its first ledger update after then undone by reading that
  # update's old values, in one query. Agent views drop a fact the owner
  # corrected by its review now, never the one it had then.
  defp fact_rows(_scope, nil), do: Fact

  defp fact_rows(scope, %DateTime{} = as_of) do
    first =
      from(r in "change_rows",
        where:
          r.table_name == "facts" and r.op == "UPDATE" and r.at > type(^as_of, :utc_datetime_usec)
      )
      |> Repo.newest([:row_id], asc: :at)

    first_update =
      from r in "change_rows",
        where: r.id in subquery(first),
        select: %{row_id: r.row_id, old: r.old}

    query =
      from f in Fact,
        left_join: h in subquery(first_update),
        on: h.row_id == type(f.id, :string),
        where: f.inserted_at <= ^as_of,
        select_merge: %{
          status: type(then_text(h, f.status, "status"), f.status),
          review: type(then_text(h, f.review, "review"), f.review),
          end_reason: type(then_text(h, f.end_reason, "end_reason"), f.end_reason),
          retired_at: type(then_time(h, f.retired_at, "retired_at"), f.retired_at),
          valid_from: type(then_time(h, f.valid_from, "valid_from"), f.valid_from),
          valid_to: type(then_time(h, f.valid_to, "valid_to"), f.valid_to),
          replaced_by_id:
            type(
              fragment(
                "CASE WHEN ? IS NULL THEN ? ELSE ? END",
                h.row_id,
                f.replaced_by_id,
                type(fragment("(?->>'replaced_by_id')", h.old), Ecto.UUID)
              ),
              f.replaced_by_id
            ),
          agent_changed:
            type(
              fragment(
                "CASE WHEN ? IS NULL THEN ? ELSE ? END",
                h.row_id,
                f.agent_changed,
                type(fragment("(?->>'agent_changed')", h.old), :boolean)
              ),
              f.agent_changed
            )
        }

    if scope.retired,
      do: subquery(query),
      else: subquery(where(query, [f], f.review != :corrected))
  end

  @doc "Sources without a project are Personal. Work requires an explicit Work project."
  def visible_sources(domain) when domain in [:personal, :owner], do: from(s in Source)

  def visible_sources(:work) do
    from s in Source,
      where:
        fragment(
          "EXISTS (SELECT 1 FROM projects p WHERE p.id = ? AND p.domain = 'work')",
          s.project_id
        )
  end

  defp fact_key(ref) do
    case Ontic.UUID.cast_text(ref) do
      {:ok, id} -> {:id, id}
      :error -> if Ref.valid?(ref), do: {:ref, ref}
    end
  end

  defp fetch_fact(id_or_ref, scope) when is_binary(id_or_ref) do
    case fact_key(id_or_ref) do
      nil -> {:error, :unknown_fact}
      key -> one_fact(scope, key)
    end
  end

  defp fetch_fact(_id_or_ref, _scope), do: {:error, :unknown_fact}

  defp one_fact(scope, {field, value}) do
    case Repo.one(
           from([fact: f] in visible_facts(scope),
             where: field(f, ^field) == ^value,
             preload: [:subject, :object_node]
           )
         )
         |> attach_source_gone(scope.personal) do
      nil -> {:error, :unknown_fact}
      fact -> {:ok, fact}
    end
  end

  ## Internals

  defp transact(actor, reason, fun, opts \\ []) do
    case Ledger.transact(actor, reason, fun, opts) do
      {:ok, {_change, result}} -> {:ok, result}
      {:error, _reason} = error -> error
    end
  end

  # Writers of one (subject, predicate) run one at a time until commit.
  @doc false
  # `notes: false` when the caller holds the project's decision key, or knows that no
  # decision is the subject.
  def lock_fact_slot!(subject_id, predicate, opts \\ []) do
    subject_id = Ecto.UUID.cast!(subject_id)
    Repo.advisory_lock!("facts:#{subject_id}:#{predicate}")

    if predicate == "note" and Keyword.get(opts, :notes, true), do: lock_notes!(subject_id)
  end

  @doc false
  def decision_key(project_id), do: "project_decisions:" <> Ecto.UUID.cast!(project_id)

  # A note can name its own project or inherit the decision's. Settlement
  # may change several notes on this subject in one transaction.
  defp lock_notes!(subject_id) do
    Repo.all(
      from n in Node,
        left_join: f in Fact,
        on: f.subject_id == n.id and f.predicate == "note",
        where: n.id == ^subject_id and n.kind_key == "decision",
        distinct: true,
        select: {n.project_id, f.project_id}
    )
    |> tap(fn
      [{owner, _} | _] -> lock_owner!(owner)
      [] -> :ok
    end)
    |> Enum.flat_map(fn {node, fact} -> [node, fact] end)
    |> lock_projects!()
  end

  # Global order for both shared and exclusive locks is owner_key, then
  # profile_domain, sorted decision keys, then sessions row locks.
  # The owner lock precedes publication locks. A first attachment must
  # either commit before discovery or wait for the owner's new domain.
  defp owner_key(id), do: "project_domain_sync:" <> Ecto.UUID.cast!(id)

  @doc false
  def lock_owner!(nil), do: :ok
  def lock_owner!(id), do: Repo.advisory_shared_lock!(owner_key(id))

  # Whoever changes what a project agreed on takes its decision key alone, before any
  # fact slot. Two writers that share it first would wait for each other in
  # `Impact.changing/3`, which needs it alone.
  @doc false
  def lock_decisions!(nil), do: :ok

  def lock_decisions!(project_id) do
    lock_owner!(project_id)
    Repo.advisory_lock!(decision_key(project_id))
  end

  @doc false
  def lock_decision_domains!(project_id, extra_ids \\ []) do
    Repo.advisory_lock!(owner_key(project_id))

    attached =
      Repo.all(
        from f in Fact,
          join: n in Node,
          on: n.id == f.subject_id,
          where:
            n.project_id == ^project_id and n.kind_key == "decision" and
              f.predicate == "note" and not is_nil(f.project_id),
          distinct: true,
          select: f.project_id
      )

    # Serialize access changes with admission, including sharing-only updates.
    [project_id | attached ++ extra_ids]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn id ->
      if id == project_id,
        do: Repo.advisory_lock!(decision_key(id)),
        else: Repo.advisory_shared_lock!(decision_key(id))
    end)
  end

  defp lock_projects!(ids) do
    ids
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&decision_key/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(&Repo.advisory_shared_lock!/1)
  end

  defp approved_link_kind(key) when is_binary(key) or is_atom(key) do
    case Repo.get_by(LinkKind, key: to_string(key)) do
      %LinkKind{status: :approved} = link_kind -> {:ok, link_kind}
      %LinkKind{status: :proposed} -> {:error, {:proposed_predicate, to_string(key)}}
      nil -> {:error, {:unknown_predicate, to_string(key)}}
    end
  end

  defp approved_link_kind(key), do: {:error, {:unknown_predicate, inspect(key)}}

  defp link_kind(key) do
    case Repo.get_by(LinkKind, key: key) do
      nil -> {:error, {:unknown_predicate, key}}
      link_kind -> {:ok, link_kind}
    end
  end

  defp approved_kind(key) do
    case Repo.get_by(Kind, key: key) do
      %Kind{status: :approved} = kind -> {:ok, kind}
      %Kind{status: :proposed} -> {:error, {:proposed_kind, key}}
      nil -> {:error, {:unknown_kind, key}}
    end
  end

  # A node takes its project's domain unless it names one, and never names
  # work inside a personal project.
  @doc false
  # The domain a new node with these attributes takes.
  def node_domain(attrs) do
    with {:ok, project_domain} <- project_domain(Map.get(attrs, :project_id)) do
      case {domain_atom(Map.get(attrs, :domain)), project_domain} do
        {:work, :personal} ->
          {:error, {:domain_rule, "A node of a personal project is personal."}}

        {domain, _} when domain in [:work, :personal] ->
          {:ok, domain}

        {nil, nil} ->
          {:ok, :personal}

        {nil, project_domain} ->
          {:ok, project_domain}

        {other, _} ->
          {:error, {:invalid_domain, other}}
      end
    end
  end

  defp project_domain(nil), do: {:ok, nil}

  defp project_domain(project_id) do
    with {:ok, id} <- cast_id(project_id),
         domain when not is_nil(domain) <-
           Repo.one(from p in Project, where: p.id == ^id, select: p.domain) do
      {:ok, domain}
    else
      _ -> {:error, :unknown_project}
    end
  end

  defp domain_atom("work"), do: :work
  defp domain_atom("personal"), do: :personal
  defp domain_atom(domain), do: domain

  defp standing_node(id) do
    with {:ok, id} <- cast_id(id),
         %Node{retired_at: nil} = node <- Repo.get(Node, id) do
      {:ok, node}
    else
      _ -> {:error, {:unknown_node, id}}
    end
  end

  defp standing_fact(id) do
    case live_fact(id) do
      {:ok, %Fact{status: :replaced}} -> {:error, :not_standing}
      other -> other
    end
  end

  defp live_fact(id) do
    with {:ok, id} <- cast_id(id),
         %Fact{retired_at: nil} = fact <- Repo.get(Fact, id) do
      {:ok, fact}
    else
      _ -> {:error, :unknown_fact}
    end
  end

  defp cast_id(id) when is_binary(id), do: Ecto.UUID.cast(id)
  defp cast_id(_id), do: :error

  # Facts of one subject and predicate that stand: not retired, not replaced.
  defp standing_facts(subject_id, predicate) do
    Repo.all(
      from f in Fact,
        where:
          f.subject_id == ^subject_id and f.predicate == ^predicate and is_nil(f.retired_at) and
            f.status != :replaced,
        order_by: [asc: f.inserted_at]
    )
  end

  defp object(%LinkKind{object: :node, key: key}, attrs) do
    case Map.get(attrs, :object_id) do
      nil ->
        {:error, {:object_required, key}}

      id ->
        with {:ok, node} <- standing_node(id), do: {:ok, {:node, node}}
    end
  end

  defp object(%LinkKind{object: :value, key: key} = link_kind, attrs) do
    case Map.get(attrs, :value) do
      nil -> {:error, {:value_required, key}}
      value -> with {:ok, value} <- typed(link_kind, value), do: {:ok, {:value, value}}
    end
  end

  # The value as its link kind's value_type holds it, or why it does not
  # fit. Text takes anything, as before types. A date or datetime is stored
  # as its ISO 8601 text, and an enum value as the allowed value it names,
  # matched like a node name.
  defp typed(%LinkKind{value_type: :text}, value), do: {:ok, value}
  defp typed(%LinkKind{value_type: :number}, value) when is_number(value), do: {:ok, value}

  defp typed(%LinkKind{value_type: :number} = link_kind, value) when is_binary(value) do
    text = String.trim(value)

    case {Integer.parse(text), Float.parse(text)} do
      {{n, ""}, _float} -> {:ok, n}
      {_integer, {f, ""}} -> {:ok, f}
      _ -> misfit(link_kind, value)
    end
  end

  defp typed(%LinkKind{value_type: :boolean}, value) when is_boolean(value), do: {:ok, value}

  defp typed(%LinkKind{value_type: :boolean} = link_kind, value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "true" -> {:ok, true}
      "false" -> {:ok, false}
      _ -> misfit(link_kind, value)
    end
  end

  defp typed(%LinkKind{value_type: :date}, %Date{} = date), do: {:ok, Date.to_iso8601(date)}

  defp typed(%LinkKind{value_type: :date} = link_kind, value) when is_binary(value) do
    case Date.from_iso8601(String.trim(value)) do
      {:ok, date} -> {:ok, Date.to_iso8601(date)}
      {:error, _} -> misfit(link_kind, value)
    end
  end

  defp typed(%LinkKind{value_type: :datetime}, %DateTime{} = at),
    do: {:ok, DateTime.to_iso8601(at)}

  defp typed(%LinkKind{value_type: :datetime} = link_kind, value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, at, _offset} -> {:ok, DateTime.to_iso8601(at)}
      {:error, _} -> misfit(link_kind, value)
    end
  end

  defp typed(%LinkKind{value_type: :enum, allowed_values: allowed} = link_kind, value)
       when is_binary(value) do
    key = Node.normalize(value)

    case Enum.find(allowed, &(Node.normalize(&1) == key)) do
      nil -> {:error, {:value_not_allowed, link_kind.key, value, allowed}}
      found -> {:ok, found}
    end
  end

  defp typed(link_kind, value), do: misfit(link_kind, value)

  defp misfit(%LinkKind{key: key, value_type: type}, value),
    do: {:error, {:value_type, key, type, value}}

  defp object_kind({:node, node}), do: node.kind_key
  defp object_kind({:value, _value}), do: nil

  defp object_texts({:value, value}), do: %{value: {Fact, :value, value}}
  defp object_texts({:node, _node}), do: %{}

  defp screened_object({:value, _value}, texts), do: {:value, texts.value}
  defp screened_object(object, _texts), do: object

  # Each qualifier value is a string leaf the screen reads, like a value.
  defp qualifier_texts(qualifiers) when qualifiers == %{}, do: %{}
  defp qualifier_texts(qualifiers), do: %{qualifiers: {Fact, :qualifiers, qualifiers}}

  defp screened_qualifiers(texts), do: Map.get(texts, :qualifiers, %{})

  defp source_texts(sources) do
    sources
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {spec, i}, acc ->
      spec = Map.new(spec)

      acc
      # Screened whole, capped only when cited: a cap first could cut a
      # secret that crosses the cap so the screen no longer finds it.
      |> Map.put({:excerpt, i}, {FactSource, :excerpt, spec[:excerpt]})
      |> Map.put({:locator, i}, {Source, :locator, spec[:locator]})
      |> Map.put({:title, i}, {Source, :title, spec[:title]})
      |> Map.put({:url, i}, {Source, :url, spec[:url]})
    end)
  end

  defp screened_sources(sources, texts) do
    sources
    |> Enum.with_index()
    |> Enum.map(fn {spec, i} ->
      spec
      |> Map.new()
      |> Map.merge(%{
        excerpt: texts[{:excerpt, i}],
        locator: texts[{:locator, i}],
        title: texts[{:title, i}],
        url: texts[{:url, i}]
      })
    end)
  end

  @doc false
  def object_key({:node, node}), do: "node:" <> node.id

  def object_key({:value, value}) do
    digest = :crypto.hash(:sha256, Jason.encode!(canonical(value)))
    "value:" <> Base.encode16(digest, case: :lower)
  end

  defp canonical(value) when is_binary(value), do: Node.normalize(value)
  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)

  defp canonical(map) when is_map(map),
    do: map |> Enum.map(fn {k, v} -> [to_string(k), canonical(v)] end) |> Enum.sort()

  defp canonical(other), do: other

  defp insert_fact!(attrs, opts \\ []) do
    # lock_notes! already holds the owner lock. The new project may be absent from the slot.
    if attrs.predicate == "note", do: lock_projects!([attrs[:project_id]])
    {object, attrs} = Map.pop!(attrs, :object)

    object_attrs =
      case object do
        {:node, node} -> %{object_node_id: node.id}
        {:value, value} -> %{value: value, value_text: value_text(value)}
      end

    # A merge moves links it cannot refuse; merge_nodes/3 reports a loop.
    if attrs[:status] != :replaced and Keyword.get(opts, :links) != :unchecked,
      do: check_link!(attrs.predicate, attrs.subject_id, object_attrs[:object_node_id])

    Repo.insert!(
      struct!(
        Fact,
        attrs
        |> Map.merge(object_attrs)
        |> Map.merge(%{
          ref: free_ref(Keyword.get(opts, :refs, [])),
          object_key: object_key(object)
        })
        |> Map.put_new(:review, :unreviewed)
      )
    )
  end

  @doc false
  def value_text(value) when is_binary(value), do: value
  def value_text(value), do: Jason.encode!(value)

  # A link that is about to stand, newly written or back again, passes its
  # link kind's rules or rolls the whole change back: an irreflexive link
  # never runs from a node to itself (`{:error, :irreflexive}`), and an
  # acyclic link never closes a loop (`{:error, :cycle}`). The
  # predicate-wide lock comes before the read, so writers of A to B and B to
  # A take turns and the second one sees the first.
  defp check_link!(predicate, subject_id, object_id) do
    case check_link(predicate, subject_id, object_id) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp check_link(_predicate, _subject_id, nil), do: :ok

  defp check_link(predicate, subject_id, object_id) do
    case Repo.get_by(LinkKind, key: predicate) do
      %LinkKind{irreflexive: true} when subject_id == object_id ->
        {:error, :irreflexive}

      %LinkKind{acyclic: true} ->
        Repo.advisory_lock!("acyclic:#{predicate}")
        if reaches?(predicate, object_id, subject_id), do: {:error, :cycle}, else: :ok

      _link_kind ->
        :ok
    end
  end

  # Whether `to` is reachable from `from` over the standing links of
  # `predicate`, at most @loop_depth links deep. UNION, not UNION ALL, so a
  # node reached twice at one depth is walked once.
  defp reaches?(predicate, from, to) do
    start = from n in Node, where: n.id == ^from, select: %{node_id: n.id, depth: 0}

    step =
      from r in "reach",
        join: f in Fact,
        on: f.subject_id == r.node_id,
        where: f.predicate == ^predicate and is_nil(f.retired_at) and f.status != :replaced,
        where: not is_nil(f.object_node_id) and r.depth < @loop_depth,
        select: %{node_id: f.object_node_id, depth: r.depth + 1}

    from(r in "reach", where: r.node_id == type(^to, Ecto.UUID))
    |> recursive_ctes(true)
    |> with_cte("reach", as: ^union(start, ^step))
    |> Repo.exists?()
  end

  # A fact that did not stand and stands after `changes` passes the link
  # rules a new one does.
  defp restand!(%Fact{} = fact, changes) do
    if not Fact.standing?(fact) and Fact.standing?(struct(fact, changes)),
      do: check_link!(fact.predicate, fact.subject_id, fact.object_node_id)

    fact |> Ecto.Changeset.change(changes) |> Repo.update!()
  end

  # The first ref, from the given list then random draws, that no fact holds.
  @doc false
  def free_ref(candidates) do
    [ref] =
      candidates
      |> Stream.concat(Stream.repeatedly(&Ref.generate/0))
      |> Stream.filter(&Ref.valid?/1)
      |> Stream.reject(&Repo.exists?(from f in Fact, where: f.ref == ^&1))
      |> Enum.take(1)

    ref
  end

  # Cites each source on the fact, adding only the ones it lacks.
  defp cite!(fact, specs), do: cite!(fact, specs, nil)

  defp cite!(fact, specs, proposal_id) do
    Enum.each(specs, fn spec ->
      source = source!(spec, fact.project_id, proposal_id)

      unless Repo.exists?(
               from fs in FactSource, where: fs.fact_id == ^fact.id and fs.source_id == ^source.id
             ) do
        Repo.insert!(%FactSource{
          fact_id: fact.id,
          source_id: source.id,
          proposal_id: proposal_id,
          excerpt: FactSource.cap(spec[:excerpt]),
          project_id: fact.project_id
        })
      end
    end)
  end

  # The source a spec names: an existing one by id, or the one row for its
  # kind and locator, written when none exists.
  defp source!(%{source_id: id}, _project_id, nil) when is_binary(id), do: Repo.get!(Source, id)

  defp source!(spec, project_id, proposal_id) do
    kind = parse_source_kind(spec[:kind])
    locator_key = Source.locator_key(spec[:locator])

    source = %Source{
      kind: kind,
      locator: spec[:locator],
      locator_key: locator_key,
      author_account_id: spec[:author_account_id],
      url: spec[:url],
      title: spec[:title],
      observed_at: usec(spec[:observed_at]),
      project_id: Map.get(spec, :project_id, project_id)
    }

    if proposal_id, do: Source.insert_approved!(source), else: Source.insert_or_get!(source)
  end

  # A fact an agent creates cites the turn it came from.
  defp turn_source({:agent, _agent, session_id, turn}, _fact) do
    [%{kind: :harness_turn, locator: %{"session_id" => session_id, "turn" => turn}}]
  end

  defp turn_source(_actor, _fact), do: []

  defp describe({:node, node}), do: node.name
  defp describe({:value, value}), do: value_text(value)

  defp text_of(%Fact{object_node_id: nil, value: value}), do: value_text(value)

  defp text_of(%Fact{object_node_id: id}),
    do: Repo.one(from n in Node, where: n.id == ^id, select: n.name)

  defp owner?(:owner), do: true
  defp owner?({:owner, _id}), do: true
  defp owner?(_actor), do: false

  defp owner_only(actor), do: if(owner?(actor), do: :ok, else: {:error, :owner_only})

  defp now, do: DateTime.utc_now()

  # World and observed times land in microsecond columns, so a whole-second
  # time such as DateTime.from_iso8601("2026-12-04T09:00:00Z") is padded to
  # microseconds instead of raising at the insert.
  defp usec(%DateTime{microsecond: {us, _precision}} = at), do: %{at | microsecond: {us, 6}}
  defp usec(other), do: other
end
