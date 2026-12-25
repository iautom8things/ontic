defmodule Ontic.Tools.Visible do
  @moduledoc """
  What a calling session may see of the ontology, for the tools that answer
  from rows other than facts and nodes (the status family) and for the
  served-ref record. It applies the rule `Ontic.Ontology`'s reads apply.

  A fact or node is in a work session's domain when neither it nor anything
  it links to (its subject and object nodes, their projects and its own) is
  personal. Everything is in a personal session's domain. It stands when
  neither it nor its subject or object is retired. A session sees what is in
  its domain and stands.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [boolean: 1]

  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Tools.Context

  @doc "The refs among `refs` of facts the session sees."
  @spec refs(Context.t(), [String.t()]) :: [String.t()]
  def refs(_ctx, []), do: []

  def refs(ctx, refs) do
    Repo.all(from [fact: f] in standing_facts(ctx), where: f.ref in ^refs, select: f.ref)
  end

  @doc """
  A query over the facts the session sees: those in its domain that stand.
  Its bindings are named `:fact`, `:subject` and `:object`.
  """
  @spec standing_facts(Context.t()) :: Ecto.Query.t()
  def standing_facts(ctx) do
    from [fact: f, subject: s, object: o] in domain_facts(ctx),
      where: is_nil(f.retired_at) and is_nil(s.retired_at) and is_nil(o.retired_at)
  end

  @doc """
  The facts among `ids` that are in the session's domain, as
  `%{id => %{ref: ref, standing?: boolean}}`. An id left out names a fact
  outside the domain, or none.
  """
  @spec facts(Context.t(), [String.t()]) :: %{
          String.t() => %{ref: String.t(), standing?: boolean()}
        }
  def facts(ctx, ids) do
    case uuids(ids) do
      [] ->
        %{}

      ids ->
        from([fact: f, subject: s, object: o] in domain_facts(ctx),
          where: f.id in ^ids,
          select:
            {f.id,
             %{
               ref: f.ref,
               standing?:
                 boolean(is_nil(f.retired_at) and is_nil(s.retired_at) and is_nil(o.retired_at))
             }}
        )
        |> Repo.all()
        |> Map.new()
    end
  end

  @doc """
  The nodes among `ids` that are in the session's domain, retired or not,
  by id. An id left out names a node outside the domain, or none.
  """
  @spec nodes(Context.t(), [String.t()]) :: %{String.t() => Node.t()}
  def nodes(ctx, ids) do
    case uuids(ids) do
      [] ->
        %{}

      ids ->
        from([node: n] in domain_nodes(ctx), where: n.id in ^ids, select: {n.id, n})
        |> Repo.all()
        |> Map.new()
    end
  end

  @doc """
  A query over the facts in the session's domain, retired or not. Its
  bindings are named `:fact`, `:subject` and `:object`.
  """
  @spec domain_facts(Context.t()) :: Ecto.Query.t()
  def domain_facts(ctx) do
    if Context.work?(ctx),
      do: where(facts_query(), ^work_fact(List.wrap(ctx.shared_project_id))),
      else: facts_query()
  end

  @doc "Facts with the nodes and projects needed for per-row domain checks."
  def facts_query do
    from f in Fact,
      as: :fact,
      join: s in Node,
      as: :subject,
      on: s.id == f.subject_id,
      left_join: o in Node,
      as: :object,
      on: o.id == f.object_node_id,
      left_join: p in Project,
      on: p.id == f.project_id,
      left_join: sp in Project,
      on: sp.id == s.project_id,
      left_join: op in Project,
      on: op.id == o.project_id
  end

  @doc "The work-domain rule for the fact and every node and project it links."
  def work_fact, do: work_fact([])

  def work_fact(ids) do
    dynamic(
      [f, s, o, p, sp, op],
      ((s.domain == :work and (is_nil(sp.id) or sp.domain == :work)) or
         (sp.id in ^ids and sp.allow_work_profiles)) and
        (is_nil(o.id) or (o.domain == :work and (is_nil(op.id) or op.domain == :work)) or
           (op.id in ^ids and op.allow_work_profiles)) and
        (is_nil(p.id) or p.domain == :work or (p.id in ^ids and p.allow_work_profiles))
    )
  end

  @doc "The work-domain rule for a node and its project."
  def work_node(ids) do
    dynamic(
      [n, p],
      (n.domain == :work and (is_nil(p.id) or p.domain == :work)) or
        (p.id in ^ids and p.allow_work_profiles)
    )
  end

  @spec domain_nodes(Context.t()) :: Ecto.Query.t()
  def domain_nodes(ctx) do
    query = from n in Node, as: :node, left_join: p in Project, on: p.id == n.project_id

    if Context.work?(ctx),
      do: where(query, ^work_node(List.wrap(ctx.shared_project_id))),
      else: query
  end

  defp uuids(ids) do
    for id <- ids, is_binary(id), {:ok, uuid} <- [Ecto.UUID.cast(id)], uniq: true, do: uuid
  end
end
