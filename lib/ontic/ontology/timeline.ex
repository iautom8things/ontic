defmodule Ontic.Ontology.Timeline do
  @moduledoc """
  A project's decisions and fact changes in reverse chronological order
  (ontic.ontology.req.timeline_newest_first), a page of ledger changes at a
  time (ontic.ontology.req.timeline_pages).

  A page is the newest `:limit` changes (40) that wrote a fact of the
  project, older than the `:before` cursor, the time of the previous
  page's oldest change. Lists order by time, never by id
  (ontic.platform.list_ordering), so when more changes share the page's
  oldest time, the page takes all of them. It loads only those changes'
  rows, so a change never splits across pages. A decision entry dated
  before the cursor waits for the page its date falls in, so entries keep
  time order across pages. SQL decides whether a write is the first one
  naming a decision node (no earlier insert of a project fact names it) and what review
  state each write left behind (the next write's old review, or the fact's
  review now), so no read scans the project's whole history.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [boolean: 1, starts_with: 2]

  alias Ontic.Ledger.Change
  alias Ontic.Ontology.Fact
  alias Ontic.Ops.LocalZone
  alias Ontic.Projects.Project
  alias Ontic.{Agents, Ontology, Projects, Repo}
  alias Ontic.Sessions.Session

  @page 40

  @type cursor :: DateTime.t()

  @doc """
  Returns one page of timeline entries, with month headings and the project
  visit marker mixed in. An explicit :last_visit_at can override the stored
  visit. Options `:limit` and `:before` as `page/2` takes them. `:only` is the one domain of a
  link, for what such a link may see (`Ontic.Ontology.of_domain/2`).
  """
  def list(%Project{} = project, opts \\ []), do: page(project, opts).entries

  @doc """
  One page: `%{entries: entries, before: cursor, visit: visit, held: held}`,
  where `before` is the cursor of the next older page, or nil on the last
  one, `visit` the visit it placed, for the next page's `:last_visit_at`,
  and `held` the entries dated before the cursor (a backdated decision),
  for the next page's `:held`. Each page opens with its month heading, and
  a page that reaches the visit carries the marker, so a page appended
  under another reads the same as one list.
  """
  @spec page(Project.t(), keyword()) :: %{
          entries: [map()],
          before: cursor() | nil,
          visit: DateTime.t() | nil,
          held: [map()]
        }
  def page(%Project{} = project, opts \\ []) do
    visit = Keyword.get_lazy(opts, :last_visit_at, fn -> last_visit(project.id) end)
    limit = opts |> Keyword.get(:limit, @page) |> max(1)
    node_ids = Projects.node_ids(project)

    {writes, more?} = load_page_writes(project, node_ids, opts[:before], limit, opts[:only])

    before = if more?, do: writes |> Enum.map(& &1.at) |> Enum.min(DateTime)

    {entries, held} =
      writes
      |> entries()
      |> attach_actors()
      |> Enum.concat(Keyword.get(opts, :held, []))
      |> Enum.sort_by(&{DateTime.to_unix(&1.at, :microsecond), &1.fact.ref}, :desc)
      |> hold_back(before)

    %{entries: decorate(entries, visit, more?), before: before, visit: visit, held: held}
  end

  # Older pages hold only changes before the cursor, but a decision is
  # dated by its world time, so one dated before the cursor waits for the
  # page whose changes it falls among.
  defp hold_back(entries, nil), do: {entries, []}

  defp hold_back(entries, before),
    do: Enum.split_while(entries, &(DateTime.compare(&1.at, before) != :lt))

  defp before(nil), do: true
  defp before(%DateTime{} = at), do: dynamic([_r, _pf, c], c.at < ^at)

  # Single CTE pipeline: materializes visible project facts once, selects the
  # newest `limit` changes (plus any sharing the cutoff timestamp) via
  # ROW_NUMBER(), computes each write's next review via LEAD() over only the
  # page's fact row_ids, and identifies first decision inserts via ROW_NUMBER()
  # over only the page's inserted decision nodes — eliminating correlated
  # change_rows SubPlans and 4x facts Seq Scans.
  defp load_page_writes(project, node_ids, before_cursor, limit, only) do
    project_facts =
      from [fact: f, subject: s, object: o] in history(project, only),
        where:
          f.project_id == ^project.id or f.subject_id in ^node_ids or
            f.object_node_id in ^node_ids,
        select: %{
          id: f.id,
          row_id: type(f.id, :string),
          ref: f.ref,
          subject_id: f.subject_id,
          object_node_id: f.object_node_id,
          subject_kind_key: s.kind_key,
          object_kind_key: o.kind_key
        }

    distinct_changes =
      from r in "change_rows",
        join: pf in "project_facts",
        on: pf.row_id == r.row_id,
        join: c in Change,
        on: c.id == r.change_id,
        where: r.table_name == "facts",
        where: ^before(before_cursor),
        distinct: true,
        select: %{id: c.id, at: c.at}

    ranked_changes =
      from dc in "distinct_changes",
        windows: [w: [order_by: [desc: dc.at]]],
        select: %{
          id: dc.id,
          at: dc.at,
          rn: over(row_number(), :w)
        }

    page_cutoff =
      from rc in "ranked_changes",
        where: rc.rn <= ^limit,
        select: %{min_at: min(rc.at)}

    page_changes =
      from rc in "ranked_changes",
        join: pc in "page_cutoff",
        on: true,
        where: rc.rn <= ^limit or rc.at == pc.min_at,
        select: %{
          id: rc.id,
          at: rc.at,
          has_more:
            fragment("EXISTS (SELECT 1 FROM distinct_changes dc WHERE dc.at < ?)", pc.min_at)
        }

    page_writes =
      from r in "change_rows",
        join: pc in "page_changes",
        on: pc.id == r.change_id,
        join: pf in "project_facts",
        on: pf.row_id == r.row_id,
        where: r.table_name == "facts",
        select: %{
          change_row_id: r.id,
          change_id: r.change_id,
          row_id: r.row_id,
          op: r.op,
          old_review: fragment("?->>'review'", r.old),
          row_at: r.at,
          has_more: pc.has_more,
          fact_id: pf.id,
          subject_id: pf.subject_id,
          object_node_id: pf.object_node_id,
          subject_kind_key: pf.subject_kind_key,
          object_kind_key: pf.object_kind_key
        }

    page_row_ids =
      from pw in "page_writes",
        distinct: true,
        select: %{row_id: pw.row_id}

    row_reviews =
      from n in "change_rows",
        join: pri in "page_row_ids",
        on: pri.row_id == n.row_id,
        where: n.table_name == "facts",
        windows: [rw: [partition_by: n.row_id, order_by: [asc: n.at, asc: n.op]]],
        select: %{
          change_row_id: n.id,
          next_old_review: over(lead(fragment("?->>'review'", n.old)), :rw)
        }

    subject_decisions =
      from pw in "page_writes",
        where: pw.op == "INSERT" and pw.subject_kind_key == "decision",
        select: %{node_id: pw.subject_id}

    object_decisions =
      from pw in "page_writes",
        where: pw.op == "INSERT" and pw.object_kind_key == "decision",
        select: %{node_id: pw.object_node_id}

    page_decision_nodes = union(subject_decisions, ^object_decisions)

    subject_mentions =
      from pdn in "page_decision_nodes",
        join: pf in "project_facts",
        on: pf.subject_id == pdn.node_id,
        select: %{node_id: pdn.node_id, fact_id: pf.id, row_id: pf.row_id, ref: pf.ref}

    object_mentions =
      from pdn in "page_decision_nodes",
        join: pf in "project_facts",
        on: pf.object_node_id == pdn.node_id,
        select: %{node_id: pdn.node_id, fact_id: pf.id, row_id: pf.row_id, ref: pf.ref}

    decision_fact_links = union(subject_mentions, ^object_mentions)

    decision_mentions =
      from dfl in "decision_fact_links",
        join: er in "change_rows",
        on: er.table_name == "facts" and er.row_id == dfl.row_id and er.op == "INSERT",
        windows: [dm: [partition_by: dfl.node_id, order_by: [asc: er.at, asc: dfl.ref]]],
        select: %{
          node_id: dfl.node_id,
          fact_id: dfl.fact_id,
          rn: over(row_number(), :dm)
        }

    first_decision_facts =
      from dm in "decision_mentions",
        where: dm.rn == 1,
        distinct: true,
        select: %{node_id: dm.node_id, fact_id: dm.fact_id}

    rows =
      from(pw in "page_writes",
        join: f in Fact,
        on: f.id == pw.fact_id,
        join: s in assoc(f, :subject),
        left_join: o in assoc(f, :object_node),
        join: c in Change,
        on: c.id == pw.change_id,
        left_join: rr in "row_reviews",
        on: rr.change_row_id == pw.change_row_id,
        left_join: fdf_s in "first_decision_facts",
        on: pw.op == "INSERT" and fdf_s.node_id == f.subject_id and fdf_s.fact_id == f.id,
        left_join: fdf_o in "first_decision_facts",
        on: pw.op == "INSERT" and fdf_o.node_id == f.object_node_id and fdf_o.fact_id == f.id,
        order_by: [asc: pw.row_at, asc: pw.op, asc: f.ref],
        select: %{
          fact:
            struct(f, [
              :id,
              :ref,
              :subject_id,
              :predicate,
              :value,
              :value_text,
              :valid_from,
              :inserted_at,
              :review,
              :status,
              :retired_at,
              :agent_changed
            ]),
          subject: map(s, [:id, :kind_key, :name]),
          object: map(o, [:id, :kind_key, :name]),
          change: map(c, [:actor_kind, :actor_id]),
          # A conflict reason may quote the other domain's assertion.
          confirmation: boolean(starts_with(c.reason, "Confirmed ")),
          change_id: c.id,
          undo: c.undoes_change_id,
          at: c.at,
          op: pw.op,
          old_review: pw.old_review,
          review_after: coalesce(rr.next_old_review, type(f.review, :string)),
          first_decision:
            boolean(
              pw.op == "INSERT" and (not is_nil(fdf_s.fact_id) or not is_nil(fdf_o.fact_id))
            ),
          has_more: type(pw.has_more, :boolean)
        }
      )
      |> with_cte("project_facts", as: ^project_facts)
      |> with_cte("distinct_changes", as: ^distinct_changes)
      |> with_cte("ranked_changes", as: ^ranked_changes)
      |> with_cte("page_cutoff", as: ^page_cutoff)
      |> with_cte("page_changes", as: ^page_changes)
      |> with_cte("page_writes", as: ^page_writes)
      |> with_cte("page_row_ids", as: ^page_row_ids)
      |> with_cte("row_reviews", as: ^row_reviews)
      |> with_cte("page_decision_nodes", as: ^page_decision_nodes)
      |> with_cte("decision_fact_links", as: ^decision_fact_links)
      |> with_cte("decision_mentions", as: ^decision_mentions)
      |> with_cte("first_decision_facts", as: ^first_decision_facts)
      |> Repo.all()

    more? =
      case rows do
        [%{has_more: flag} | _] -> flag == true
        [] -> false
      end

    writes =
      Enum.map(rows, fn write ->
        fact =
          Map.merge(write.fact, %{
            subject: write.subject,
            object_node: write.object,
            source_gone: false
          })

        write
        |> Map.delete(:has_more)
        |> Map.put(:fact, fact)
      end)

    {writes, more?}
  end

  defp history(project, nil), do: Ontology.project_history_query(project.domain)
  defp history(project, only), do: project |> history(nil) |> Ontology.of_domain(only)

  @doc "When the owner last looked at a conversation of the project, there or from a linked machine."
  @spec last_visit(String.t()) :: DateTime.t() | nil
  def last_visit(project_id) do
    Repo.one(from s in Session, where: s.project_id == ^project_id, select: max(s.last_visit_at))
  end

  defp entries(writes) do
    decisions =
      for %{first_decision: true} = write <- writes,
          do: entry(:decision, write, write.fact.valid_from)

    decision_changes = MapSet.new(decisions, & &1.change_id)

    changes =
      writes
      |> Enum.map(&with_review_change/1)
      |> Enum.group_by(& &1.change_id)
      |> Enum.flat_map(fn {_id, writes} ->
        write = Enum.find(writes, & &1.restored?) || change_write(writes)

        if MapSet.member?(decision_changes, write.change_id),
          do: [],
          else: [entry(:fact_change, write)]
      end)

    decisions ++ changes
  end

  # What a write did to its fact's review: the review it left behind is
  # the next write's old review, or the fact's review now.
  defp with_review_change(write) do
    review = write.review_after
    old_review = write.old_review
    corrected? = write.op == "UPDATE" and old_review != "corrected" and review == "corrected"
    restored? = write.undo != nil and old_review == "corrected" and review != "corrected"

    confirmed? =
      write.op == "UPDATE" and old_review != "confirmed" and review == "confirmed" and
        write.confirmation

    Map.merge(write, %{corrected?: corrected?, restored?: restored?, confirmed?: confirmed?})
  end

  defp change_write(writes) do
    case Enum.split_while(writes, &(not &1.corrected?)) do
      {_, [retired | later]} ->
        # A correction retires the old value, then writes the replacement.
        Enum.find(later, retired, fn write ->
          write.fact.subject_id == retired.fact.subject_id and
            write.fact.predicate == retired.fact.predicate
        end)

      {_, []} ->
        Enum.find(writes, &(&1.op == "INSERT")) || hd(writes)
    end
  end

  defp entry(kind, write, effective_at \\ nil) do
    %{
      kind: kind,
      at: effective_at || write.at,
      fact: write.fact,
      change_id: write.change_id,
      change: write.change,
      action: action(kind, write)
    }
  end

  defp action(:fact_change, %{undo: undo}) when not is_nil(undo), do: :undid
  defp action(:fact_change, %{confirmed?: true}), do: :confirmed
  defp action(_kind, _write), do: nil

  defp attach_actors(entries) do
    ids = for %{change: %{actor_kind: :agent, actor_id: id}} <- entries, do: id
    agents = Agents.actors(ids)

    Enum.map(entries, fn entry ->
      {actor, name} = actor(entry.change, agents)
      Map.merge(entry, %{actor: actor, actor_name: name})
    end)
  end

  defp actor(%{actor_kind: :owner}, _agents), do: {:owner, "You"}
  defp actor(%{actor_kind: :backfill}, _agents), do: {:system, "Backfill"}

  defp actor(%{actor_kind: :remote_agent, actor_id: id}, _),
    do: {:remote, Change.remote_agent(id)}

  defp actor(%{actor_kind: :agent, actor_id: id}, agents) do
    agent = agents[id]
    {agent, if(agent, do: agent.name, else: "Unknown agent")}
  end

  defp actor(_change, _agents), do: {:system, "Ontic"}

  @doc """
  `entries` in time order, newest first, under their months in this machine's time zone, with the
  marker at `visit`.
  """
  @spec decorate([map()], DateTime.t() | nil, boolean()) :: [map()]
  def decorate([], _visit, _more?), do: []

  def decorate(entries, visit, more?) do
    {newer, older} =
      if visit,
        do: Enum.split_while(entries, &(DateTime.compare(&1.at, visit) == :gt)),
        else: {entries, []}

    # Past the last entry of a page with more after it, the visit belongs
    # to a later page.
    rows =
      if visit && (older != [] or not more?),
        do: newer ++ [%{kind: :visit, at: visit} | older],
        else: newer

    rows
    |> Enum.flat_map_reduce(nil, fn
      %{kind: :visit} = row, month ->
        {[row], month}

      row, previous ->
        local = DateTime.shift_zone!(row.at, LocalZone.name(), LocalZone)
        month = {local.year, local.month}
        heading = %{kind: :month, at: local}
        {if(month == previous, do: [row], else: [heading, row]), month}
    end)
    |> elem(0)
  end
end
