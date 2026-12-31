defmodule OnticWeb.LinkedTruth do
  @moduledoc """
  The brief, the map and the look at an earlier day of a project on a linked machine
  (ontic.web.project.req.linked_truth), and one of its facts.

  `OnticWeb.Peer.ProjectController` answers with `answer/3` and `answer_fact/3`, in the domains
  the link serves. `read/4` and `fact/3` ask from the other side.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Shown
  alias Ontic.{Ontology, Paths, Repo}
  alias Ontic.Ontology.{Fact, ImpactScan, Resolver}
  alias OnticWeb.Components.FactAuthorSheet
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
          health: %{String.t() => non_neg_integer()} | nil,
          revisions: [{String.t(), String.t()}] | nil
        }

  @typedoc "What a changed decision affects there, as `Ontic.Ontology.ImpactScan` finds it."
  @type report :: %{
          will: [String.t()],
          may: [{String.t(), pos_integer(), String.t()}],
          missing: [String.t()],
          reason: String.t()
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
      only = LinkedProjects.only(domains)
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
         "revisions" => if(truth.at, do: [], else: revisions(project, only)),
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

  defp revisions(project, only) do
    for {ref, {_old, fact}} <- ImpactScan.changes(Resolver.agreements(project, only)),
        do: %{ref: ref, name: fact.subject.name}
  end

  @doc """
  What the changed decision `ref` of the project `slug` affects here, for a link that serves
  `domains`. No folder of this machine is named.
  """
  @spec answer_impact(String.t(), term(), LinkedProjects.domains()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def answer_impact(slug, ref, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      case ImpactScan.run(project, ref, LinkedProjects.only(domains)) do
        nil ->
          {:error, "Reload the current decisions and try again."}

        report ->
          may = for {at, line, text} <- report.may, do: %{source: at, line: line, text: text}
          missing = for source <- report.missing, do: inside(source, project.workdir)
          {:ok, %{report | may: may, missing: Enum.uniq(missing)}}
      end
    end
  end

  defp inside(root, root) when is_binary(root), do: "The project's folder"

  # A link in the folder can lead out of it.
  defp inside(source, root),
    do: source |> String.replace_prefix("#{root}/", "") |> Paths.names_only()

  @doc """
  Adds a decision of the owner to the project `slug` here, as Add decision does. Answers the fact
  and the change, for Undo.
  """
  @spec add(String.t(), map(), LinkedProjects.domains()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def add(slug, params, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains),
         {:ok, %{fact: fact}} <-
           FactAuthorSheet.decide(
             project,
             text(params["title"], 200),
             text(params["text"], 10_000)
           ) do
      {:ok, %{"id" => fact.id, "change" => Facts.last_change(fact.id)}}
    end
  end

  defp text("" <> text, most), do: String.slice(text, 0, most)
  defp text(_none, _most), do: ""

  defp ids(refs),
    do: Map.new(Repo.all(from f in Fact, where: f.ref in ^refs, select: {f.ref, f.id}))

  @doc """
  The fact `ref` here, ended or not, as `OnticWeb.ThreadLive.RemoteFact` draws it. One that a link
  for `domains` may not see reads as one that is not here.
  """
  @spec answer_fact(String.t(), term(), LinkedProjects.domains()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def answer_fact(slug, ref, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains),
         %{} = json <- is_binary(ref) && fact_json(ref, project, domains),
         %{} = json <- seen_by(json, LinkedProjects.only(domains)) do
      {:ok, json}
    else
      :none -> :none
      _unseen -> {:error, "There is no such fact."}
    end
  end

  defp fact_json(ref, project, {:opened, _only} = reach),
    do: RemoteFact.json(ref, project.domain, reach)

  defp fact_json(ref, _project, domains),
    do: RemoteFact.json(ref, ReadController.key_focus(domains))

  # One about a thing that is gone reads as it stands, and takes no tap.
  defp seen_by(json, only) do
    case MemoryFacts.get(json.id, only) do
      nil -> if only == nil, do: json
      fact -> Map.merge(json, LinkedMemory.taps(%{fact | needs_review: json.needs_review}))
    end
  end

  ## The machine that asks

  @doc "What `answer/3` says of project `slug` on the machine `name`, as the page draws it."
  @spec read(String.t(), String.t(), String.t() | nil, boolean()) ::
          {:ok, found()} | {:gone, String.t()} | {:error, String.t() | nil}
  def read(name, slug, date, changes?) do
    params = if date, do: [date: date, view: if(changes?, do: "changes", else: "past")], else: []

    with %{allowed_domains: domains} <- Shown.get(name),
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
         health: health(json["health"]),
         revisions: revisions(json["revisions"])
       }}
    else
      nil -> {:error, LinkedAsk.away(name, "map and changes")}
      {:gone, why} -> {:gone, why}
      {:error, why} -> {:error, if(date != nil or lists?(name), do: why)}
    end
  end

  # An older Ontic names none, and takes no decision from here either.
  defp revisions(rows) when is_list(rows),
    do: for(%{"ref" => "" <> ref, "name" => "" <> name} <- rows, do: {ref, name})

  defp revisions(_none), do: nil

  defp health(%{} = counts) do
    counts = Map.take(counts, Facts.reviews())

    if map_size(counts) == length(Facts.reviews()) and
         Enum.all?(counts, fn {_key, count} -> is_integer(count) end),
       do: counts
  end

  defp health(_none), do: nil

  # A machine that cannot list the decisions either is named by that list.
  defp lists?(name),
    do: match?({_name, nil}, List.keyfind(LinkedAsk.machines("facts"), name, 0))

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

  @doc "What the changed decision `ref` of project `slug` affects on the machine `name`."
  @spec impact(String.t(), String.t(), String.t()) :: {:ok, report()} | {:error, String.t()}
  def impact(name, slug, ref) do
    # It reads the files, the tickets and the conversations of the project there.
    case LinkedProjects.ask(name, slug, "impact", "checks of a change", [ref: ref], wait: :long) do
      {:ok, json} ->
        {:ok,
         %{
           will: words(json["will"]),
           may:
             for(
               %{"source" => "" <> source, "line" => line, "text" => "" <> text} <-
                 List.wrap(json["may"]),
               is_integer(line),
               do: {source, line, text}
             ),
           missing: words(json["missing"]),
           reason: word(json["reason"]) || ""
         }}

      {_silent, why} ->
        {:error, why}
    end
  end

  defp words(list), do: for("" <> word <- List.wrap(list), do: word)

  @doc "Adds a decision to project `slug` on the machine `name`, once. Answers the change, for Undo."
  @spec decide(String.t(), String.t(), map()) ::
          {:ok, %{id: String.t(), change: String.t() | nil}} | {:error, String.t()}
  def decide(name, slug, params) do
    case LinkedAsk.post(name, LinkedProjects.path(slug, "decisions"), params) do
      {:ok, %{"id" => "" <> id} = json} -> {:ok, %{id: id, change: word(json["change"])}}
      {:ok, _unreadable} -> {:error, LinkedAsk.undone(name, :late)}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc "The fact `ref` of project `slug` on the machine `name`, as `answer_fact/3` sends it."
  @spec fact(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, {:refused, String.t()} | String.t()}
  def fact(name, slug, ref) do
    with {:gone, why} <- LinkedProjects.ask(name, slug, "fact", "single facts", ref: ref),
         do: {:error, {:refused, why}}
  end
end
