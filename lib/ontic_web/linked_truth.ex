defmodule OnticWeb.LinkedTruth do
  @moduledoc """
  The brief, the map and the look at an earlier day of a project on a linked machine
  (ontic.web.project.req.linked_truth), and one of its facts.

  `OnticWeb.Peer.ProjectController` answers with `answer/3` and `answer_fact/3`, in the domains
  the link serves. `read/4` and `fact/3` ask from the other side.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Store
  alias Ontic.{Ontology, Repo}
  alias Ontic.Ontology.Fact
  alias OnticWeb.{LinkedAsk, LinkedMemory, LinkedProjects, MemoryFacts}
  alias OnticWeb.Peer.ReadController
  alias OnticWeb.ProjectLive.{Facts, Truth}
  alias OnticWeb.ThreadLive.RemoteFact

  @typedoc "A fact on the other machine: its `ref` there, and `here` its ref on this one, if any."
  @type place :: %{ref: String.t(), here: String.t() | nil}

  @type found :: %{
          brief: [{String.t(), String.t()}],
          links: [map()],
          rows: [map()],
          capped?: boolean(),
          health: %{String.t() => non_neg_integer()} | nil
        }

  ## The machine that answers

  @doc """
  The brief and the map of the project `slug` here for a link that serves `domains`. With a `date`
  they are those of that day, with its facts, or with `view` changes what changed since. Over a
  link for one domain nothing tells of the other.
  """
  @spec answer(String.t(), map(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer(slug, params, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      only = one(domains)
      labels = Facts.labels()
      truth = Truth.load(project, params["date"], params["view"] == "changes", labels, only)

      links =
        Ontology.neighbors(project.node_id,
          as: {:agent, project.domain},
          as_of: truth.at,
          only: only
        )

      ids = ids(for %{ref: ref} <- links, do: ref)

      {:ok,
       %{
         "brief" => for({text, ref} <- truth.brief, do: %{"text" => text, "ref" => ref}),
         "links" =>
           for link <- links do
             link |> Truth.link(labels) |> Map.merge(%{ref: link[:ref], id: ids[link[:ref]]})
           end,
         # Without a day the list of decisions stands there instead.
         "rows" =>
           if(truth.at, do: Enum.map(truth.rows, &row_json(&1, project, labels)), else: []),
         "capped" => truth.capped?,
         "health" => project |> Facts.stats(only) |> Map.take(Facts.reviews())
       }}
    end
  end

  defp row_json({fact, change}, project, labels) do
    statement = Facts.decision_statement(fact, labels)

    %{fact: fact, statement: statement, superseded: nil, changed_by: nil}
    |> LinkedMemory.row_json(project)
    |> Map.merge(%{kind: Facts.item(fact, project).kind_key, change: change})
  end

  defp ids(refs),
    do: Map.new(Repo.all(from f in Fact, where: f.ref in ^refs, select: {f.ref, f.id}))

  @doc """
  The fact `ref` here, ended or not, as `OnticWeb.ThreadLive.RemoteFact` draws it. One that a link
  for `domains` may not see reads as one that is not here.
  """
  @spec answer_fact(String.t(), term(), LinkedProjects.domains()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def answer_fact(slug, ref, domains) do
    with {:ok, _project} <- LinkedProjects.shared(slug, domains),
         %{} = json <- is_binary(ref) && RemoteFact.json(ref, ReadController.key_focus(domains)),
         %{} = json <- seen_by(json, one(domains)) do
      {:ok, json}
    else
      :none -> :none
      _unseen -> {:error, "There is no such fact."}
    end
  end

  defp seen_by(json, nil), do: json

  defp seen_by(json, only), do: if(MemoryFacts.get(json.id, only), do: json)

  defp one(domains), do: with([only] <- Enum.uniq(domains), do: only, else: (_both -> nil))

  ## The machine that asks

  @doc "What `answer/3` says of project `slug` on the machine `name`, as the page draws it."
  @spec read(String.t(), String.t(), String.t() | nil, boolean()) ::
          {:ok, found()} | {:gone, String.t()} | {:error, String.t() | nil}
  def read(name, slug, date, changes?) do
    params = if date, do: [date: date, view: if(changes?, do: "changes", else: "past")], else: []

    with %{allowed_domains: domains} <- Store.get(name),
         {:ok, json} <- LinkedProjects.ask(name, slug, "truth", "map and changes", params) do
      {:ok,
       %{
         brief:
           for(
             %{"text" => "" <> text, "ref" => "" <> ref} <- List.wrap(json["brief"]),
             do: {text, ref}
           ),
         links: links(json["links"]),
         rows: rows(json["rows"], domains),
         capped?: json["capped"] == true,
         health: health(json["health"])
       }}
    else
      nil -> {:error, LinkedAsk.away(name, "map and changes")}
      {:gone, why} -> {:gone, why}
      {:error, why} -> {:error, if(date != nil or lists?(name), do: why)}
    end
  end

  defp health(%{} = counts) do
    counts = Map.take(counts, Facts.reviews())

    if map_size(counts) == length(Facts.reviews()) and
         Enum.all?(counts, fn {_key, count} -> is_integer(count) end),
       do: counts
  end

  defp health(_none), do: nil

  # A machine that cannot list the decisions either is named by that list.
  defp lists?(name),
    do: match?({_name, nil}, List.keyfind(LinkedAsk.machines("project_facts", "", ""), name, 0))

  defp links(links) do
    links =
      for %{"label" => "" <> label, "kind" => "" <> kind} = link <- List.wrap(links) do
        %{
          label: label,
          kind: kind,
          fold: word(link["fold"]),
          ref: word(link["ref"]),
          id: link["id"]
        }
      end

    here = LinkedMemory.here(Enum.map(links, & &1.id))
    for link <- links, link.fold || link.ref, do: Map.put(link, :here, here[link.id])
  end

  defp rows(rows, domains) do
    changes = for %{"id" => id} = row <- List.wrap(rows), into: %{}, do: {id, word(row["change"])}

    for %{fact: %{ref: "" <> _}} = row <- LinkedMemory.rows(rows, domains),
        do: Map.put(row, :change, changes[row.fact.id])
  end

  defp word("" <> _ = word) when word != "", do: word
  defp word(_none), do: nil

  @doc "The fact `ref` of project `slug` on the machine `name`, as `answer_fact/3` sends it."
  @spec fact(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, {:refused, String.t()} | String.t()}
  def fact(name, slug, ref) do
    with {:gone, why} <- LinkedProjects.ask(name, slug, "fact", "single facts", ref: ref),
         do: {:error, {:refused, why}}
  end
end
