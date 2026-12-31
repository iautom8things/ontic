defmodule OnticWeb.MemoryPeople do
  @moduledoc """
  The people of /memory, a page at a time by name: `OnticWeb.MemoryLive` lists this machine's with
  it, and `OnticWeb.MemoryThings` answers a linked one.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [matches: 2]

  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Projects.Project
  alias Ontic.{People, Repo}
  alias OnticWeb.MemoryFacts

  @page_size 50

  @typedoc "A person: the `accounts` in words, and how many standing facts name them."
  @type person :: %{
          id: String.t(),
          name: String.t(),
          domain: :work | :personal,
          project: String.t() | nil,
          accounts: [String.t()],
          fact_count: non_neg_integer()
        }

  @type cursor :: {String.t(), DateTime.t()}

  @doc "The people whose name has `q`, of a `domain` and a `project_filter` when these are set."
  @spec page(map(), cursor() | nil) :: %{
          people: [person()],
          cursor: cursor() | nil,
          more?: boolean()
        }
  def page(%{q: q, domain: domain, project_filter: project}, cursor) do
    fetched =
      from(n in Node,
        as: :node,
        left_join: p in Project,
        as: :project,
        on: p.id == n.project_id,
        where: n.kind_key == "person" and is_nil(n.retired_at),
        order_by: [asc: n.name, asc: n.inserted_at],
        limit: ^(@page_size + 1),
        select: {n, p.name}
      )
      |> filter_node_domain(domain)
      |> filter_node_project(project)
      |> filter_node_search(q)
      |> after_cursor(cursor)
      |> Repo.all()

    page = Enum.take(fetched, @page_size)
    ids = for {node, _project} <- page, do: node.id
    {accounts, counts} = about(ids)

    people =
      for {node, project} <- page do
        %{
          id: node.id,
          name: node.name,
          domain: node.domain,
          project: project,
          accounts:
            for(
              a <- Map.get(accounts, node.id, []),
              do: "#{People.system_name(a.system)} #{a.external_id}"
            ),
          fact_count: Map.get(counts, node.id, 0)
        }
      end

    cursor = with {last, _project} <- List.last(page), do: {last.name, last.inserted_at}
    %{people: people, cursor: cursor, more?: length(fetched) > @page_size}
  end

  defp about([]), do: {%{}, %{}}

  defp about(ids) do
    standing = from f in Fact, where: is_nil(f.retired_at) and f.status != :replaced

    {accounts, of, to} =
      Repo.read_many([
        fn -> People.accounts_by_node(ids) end,
        fn ->
          Repo.all(
            from f in standing,
              where: f.subject_id in ^ids,
              group_by: f.subject_id,
              select: {f.subject_id, count(f.id)}
          )
        end,
        fn ->
          Repo.all(
            from f in standing,
              where: f.object_node_id in ^ids and f.object_node_id != f.subject_id,
              group_by: f.object_node_id,
              select: {f.object_node_id, count(f.id)}
          )
        end
      ])

    {accounts, Map.merge(Map.new(of), Map.new(to), fn _id, a, b -> a + b end)}
  end

  defp after_cursor(query, nil), do: query

  defp after_cursor(query, {name, inserted_at}) do
    where(
      query,
      [node: n],
      n.name > ^name or (n.name == ^name and n.inserted_at > ^inserted_at)
    )
  end

  defp filter_node_domain(query, "work"),
    do:
      where(
        query,
        [node: n, project: p],
        p.domain == :work or (is_nil(p.id) and n.domain == :work)
      )

  defp filter_node_domain(query, "personal"),
    do:
      where(
        query,
        [node: n, project: p],
        p.domain == :personal or (is_nil(p.id) and n.domain == :personal)
      )

  defp filter_node_domain(query, _other), do: query

  defp filter_node_project(query, "global"), do: where(query, [node: n], is_nil(n.project_id))

  defp filter_node_project(query, id) when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [node: n], n.project_id == ^uuid)
      :error -> query
    end
  end

  defp filter_node_project(query, _other), do: query

  defp filter_node_search(query, q) when is_binary(q) do
    trimmed = String.trim(q)

    if trimmed == "" do
      query
    else
      pattern = "%" <> MemoryFacts.escape_like(trimmed) <> "%"
      where(query, [node: n], matches(n.name, ^pattern))
    end
  end

  defp filter_node_search(query, _q), do: query
end
