defmodule Ontic.Ontology.Merging do
  @moduledoc """
  What the owner reads before two things become one (ontic.ontology.req.merge_by_hand): which
  things can be the other one, which of the two stays, and what the merge would do.
  `Ontic.Ontology.merge_nodes/3` does it and `Ontic.Ontology.unmerge/2` takes it back.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [matches: 2]

  alias Ontic.{Ontology, Repo}
  alias Ontic.Ontology.{Fact, LinkKind, Node}
  alias Ontic.Projects.Project

  @limit 8

  @typedoc "A thing to choose: `own?` when it is a project's own, `facts` how many name it."
  @type choice :: %{
          id: String.t(),
          name: String.t(),
          project: String.t() | nil,
          own?: boolean(),
          facts: non_neg_integer()
        }

  @type preview :: %{
          moves: non_neg_integer(),
          doubles: non_neg_integer(),
          loops: non_neg_integer(),
          clashes: [String.t()]
        }

  @doc "The standing thing with this id as a choice, or nil."
  @spec choice(String.t()) :: choice() | nil
  def choice(id), do: Node |> where([n], n.id == ^id) |> choices() |> List.first()

  @doc """
  The things that can be the same as `id`: of its kind and domain, and never two that each
  belong to a project. With no words these are the ones whose names look alike, best first.
  """
  @spec candidates(String.t(), String.t()) :: [choice()]
  def candidates(id, words) do
    case Repo.get(Node, id) do
      nil -> []
      node -> node |> found(String.trim(words)) |> without_projects(node) |> Enum.take(@limit)
    end
  end

  defp found(node, "") do
    ids =
      for %{a: a, b: b} <-
            Ontology.near_matches(kind: node.kind_key, touched_ids: [node.id]),
          do: if(a.id == node.id, do: b.id, else: a.id)

    by_id = Node |> where([n], n.id in ^ids) |> choices() |> Map.new(&{&1.id, &1})
    for id <- ids, choice = by_id[id], do: choice
  end

  defp found(node, words) do
    pattern = "%" <> String.replace(words, ~r/[\\%_]/, "\\\\\\0") <> "%"

    Node
    |> where([n], n.kind_key == ^node.kind_key and n.domain == ^node.domain and n.id != ^node.id)
    |> where(
      [n],
      matches(n.name, ^pattern) or matches(fragment("CAST(? AS text)", n.aliases), ^pattern)
    )
    |> order_by([n], asc: n.name)
    |> limit(50)
    |> choices()
  end

  defp without_projects(choices, node) do
    if MapSet.member?(own([node.id]), node.id),
      do: Enum.reject(choices, & &1.own?),
      else: choices
  end

  defp choices(query) do
    rows =
      Repo.all(
        from n in query,
          left_join: p in Project,
          on: p.id == n.project_id,
          where: is_nil(n.retired_at),
          select: %{id: n.id, name: n.name, project: p.name}
      )

    ids = Enum.map(rows, & &1.id)
    own = own(ids)
    counts = Ontology.standing_fact_counts_for_nodes(ids)

    for row <- rows,
        do: Map.merge(row, %{own?: row.id in own, facts: Map.get(counts, row.id, 0)})
  end

  @doc "Which of `ids` are a project's own thing."
  @spec own([String.t()]) :: MapSet.t(String.t())
  def own(ids),
    do: MapSet.new(Repo.all(from p in Project, where: p.node_id in ^ids, select: p.node_id))

  @doc """
  The two ids with the one that stays first: a project's own thing, else the older one. `own`
  is what `own/1` gives for them.
  """
  @spec order(String.t(), String.t(), MapSet.t(String.t())) :: {String.t(), String.t()}
  def order(a, b, own) do
    cond do
      a in own -> {a, b}
      b in own -> {b, a}
      true -> {min(a, b), max(a, b)}
    end
  end

  @doc """
  What the merge would do: how many facts move, how many of them the other one has too, how many
  link the two to each other and end, and the names of the relations that hold one value and have
  another one on each side. It writes nothing.
  """
  @spec preview(String.t(), String.t()) :: preview()
  def preview(stays, goes) do
    here = MapSet.new(naming(stays), &{&1.subject_id, &1.predicate, &1.object_key})
    moved = Enum.map(naming(goes), &moved(&1, stays, goes))
    {loops, moves} = Enum.split_with(moved, &loop?(&1, stays))
    doubles = Enum.count(moves, &(&1 in here)) + length(moves) - length(Enum.uniq(moves))

    %{
      moves: length(moves),
      doubles: doubles,
      loops: length(loops),
      clashes: clashes(here, moves, stays)
    }
  end

  defp naming(id) do
    Repo.all(
      from f in Fact,
        where: f.subject_id == ^id or f.object_node_id == ^id,
        where: is_nil(f.retired_at) and f.status != :replaced,
        select: %{
          subject_id: f.subject_id,
          predicate: f.predicate,
          object_key: f.object_key,
          object_id: f.object_node_id
        }
    )
  end

  defp moved(fact, stays, goes) do
    subject = if fact.subject_id == goes, do: stays, else: fact.subject_id

    object =
      if fact.object_id == goes,
        do: Ontology.object_key({:node, %{id: stays}}),
        else: fact.object_key

    {subject, fact.predicate, object}
  end

  defp loop?({subject, _predicate, object}, stays),
    do: subject == stays and object == Ontology.object_key({:node, %{id: stays}})

  defp clashes(here, moves, stays) do
    values = fn facts ->
      for {^stays, predicate, object} <- facts, reduce: %{} do
        all -> Map.update(all, predicate, MapSet.new([object]), &MapSet.put(&1, object))
      end
    end

    ours = values.(here)
    theirs = values.(moves)

    differ =
      for {predicate, object} <- theirs, ours[predicate], ours[predicate] != object, do: predicate

    Repo.all(
      from k in LinkKind,
        where: k.key in ^differ and k.cardinality == :one,
        order_by: k.label,
        select: k.label
    )
  end

  @doc "The things that were merged into `id`, newest first."
  @spec merged_into(String.t()) :: [%{id: String.t(), name: String.t(), at: DateTime.t()}]
  def merged_into(id) do
    Repo.all(
      from n in Node,
        where: n.merged_into_id == ^id,
        order_by: [desc: n.retired_at],
        limit: @limit,
        select: %{id: n.id, name: n.name, at: n.retired_at}
    )
  end
end
