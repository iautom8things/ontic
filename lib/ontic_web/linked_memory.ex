defmodule OnticWeb.LinkedMemory do
  @moduledoc """
  The facts and decisions of a linked machine on /memory (ontic.web.shell.req.linked_memory).

  `OnticWeb.Peer.MemoryController` answers with `answer/2` and `run/2`, in the domains the link
  serves. `read/2` and `act/2` ask it from the other side, only while the owner has that machine
  open there. A link for one domain gets the facts of that domain's projects, none without a project
  and none of a project of the other domain, also one the owner opened to it. It gets no hint that
  there are more.
  """
  alias Ontic.{Instances, Ontology, Repo}
  alias Ontic.Fleet.Shown
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Projects.Project
  alias OnticWeb.{FactComponents, LinkedAsk, LinkedProjects, MemoryFacts}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ProjectLive.{Facts, Truth}

  import Ecto.Query, only: [from: 2]

  @path "/peer/v1/operator/memory"
  @domains [:work, :personal]
  @page_size 50
  @acts [:confirm, :correct, :retire]
  @reviews ~w(confirmed needs_review conflict put_away)
  @fact ~w(id ref status review agent_changed retired_at end_reason inserted_at predicate)a

  @typedoc """
  A fact of a linked machine as a row draws it. `seen` is the version it had, `acts` what the
  owner can do with it there, `subject` the id of its thing where that can be merged, and `here` its
  ref on this machine, when both have it.
  """
  @type row :: %{
          fact: Fact.t(),
          statement: String.t(),
          value: String.t(),
          kind: String.t() | nil,
          subject: String.t() | nil,
          project: String.t() | nil,
          superseded: String.t() | nil,
          changed_by: String.t() | nil,
          acts: [:confirm | :correct | :retire],
          seen: String.t() | nil,
          here: String.t() | nil
        }

  ## The machine that answers

  @doc """
  One page of the facts here that a link for `domains` may see, as JSON-ready maps: all of them, or
  those of one `project`.
  """
  @spec answer(map(), LinkedProjects.domains(), Project.t() | nil, boolean()) :: map()
  def answer(params, domains, project \\ nil, whole? \\ true)

  def answer(params, {:opened, _only} = reach, %Project{id: id}, _whole?),
    do: %{wanted(params, reach, false) | project_filter: id} |> page_json(params)

  def answer(params, domains, project, whole?) do
    case Enum.uniq(domains) do
      [] ->
        %{"rows" => [], "next" => nil}

      domains ->
        whole? = project == nil and whole? and Scope.sees_all?(domains)

        wanted = %{
          wanted(params, one(domains), whole?)
          | project_filter: if(project, do: project.id, else: "")
        }

        page = page_json(wanted, params, whole?)
        if whole?, do: Map.put(page, "about", about(wanted)), else: page
    end
  end

  defp page_json(wanted, params, whole? \\ false) do
    page = MemoryFacts.page(wanted, cursor(params["after"]), Facts.labels())
    %{"rows" => rows_json(page.rows, whole?), "next" => if(page.more?, do: next(page.cursor))}
  end

  defp rows_json(rows, whole? \\ false) do
    projects = projects(rows)

    for row <- rows do
      json = row_json(row, projects[row.fact.project_id])
      if whole?, do: Map.put(json, :subject, row.fact.subject_id), else: json
    end
  end

  @doc """
  One page of a `list` of `project`, as `answer/3` sends it: the facts that Truth Health counts as
  unreviewed, conflict, changed or gone, or its decisions that need attention or are history.
  """
  @spec answer_list(map(), LinkedProjects.domains(), Project.t()) ::
          {:ok, map()} | {:error, String.t()}
  def answer_list(%{"list" => list} = params, domains, project) do
    only = LinkedProjects.only(domains)

    cond do
      list in Facts.reviews() ->
        ids = Facts.review_ids(project, list, only)

        {:ok,
         %{"q" => params["q"]} |> wanted(only, false) |> Map.put(:ids, ids) |> page_json(params)}

      list in ["attention", "history"] ->
        {:ok, decisions_json(project, list, params, only)}

      true ->
        {:error, "#{Instances.name()} has no such list."}
    end
  end

  def answer_list(_params, _domains, _project), do: {:error, "Name a list."}

  defp decisions_json(project, list, params, only) do
    %{rows: found} = Truth.decisions(project, list, text(params["q"]), Facts.labels(), only)

    found =
      with {_at, ref} <- cursor(params["after"]), do: after_ref(found, ref), else: (_ -> found)

    {page, rest} = Enum.split(found, @page_size)
    changers = if only, do: %{}, else: Facts.changers(for {fact, _mark} <- page, do: fact)
    labels = Facts.labels()

    rows =
      for {fact, mark} <- page do
        %{
          fact: fact,
          statement: Facts.decision_statement(fact, labels),
          superseded: mark,
          changed_by: changers[fact.id]
        }
      end

    last = List.last(rows)

    %{
      "rows" => rows_json(rows),
      "next" => if(rest != [], do: next({last.fact.inserted_at, last.fact.ref}))
    }
  end

  defp after_ref(found, ref),
    do: found |> Enum.drop_while(fn {fact, _mark} -> fact.ref != ref end) |> Enum.drop(1)

  defp one([only]), do: only
  defp one(_both), do: nil

  defp wanted(params, only, whole?) do
    %{
      tab: if(params["tab"] == "decisions", do: "decisions", else: "facts"),
      q: text(params["q"]),
      domain: text(params["domain"]),
      review_filter: if(params["review"] in @reviews, do: params["review"], else: ""),
      project_filter: "",
      kind_filter: "",
      subject_filter: if(whole?, do: thing(params["subject"])),
      only: only
    }
  end

  # A thing can hold facts of both domains, so only a link that sees the whole machine names one
  # (ontic.web.shell.req.linked_merge).
  defp thing(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp about(%{subject_filter: nil}), do: nil

  defp about(%{subject_filter: id}),
    do: Repo.one(from n in Node, where: n.id == ^id, select: n.name)

  defp text(value, most \\ 200)
  defp text(value, most) when is_binary(value), do: String.slice(value, 0, most)
  defp text(_none, _most), do: ""

  defp next({at, ref}), do: DateTime.to_iso8601(at) <> "|" <> ref

  defp cursor(value) when is_binary(value) do
    with [at, ref] <- String.split(value, "|", parts: 2),
         {:ok, at, 0} <- DateTime.from_iso8601(at),
         do: {at, ref},
         else: (_other -> nil)
  end

  defp cursor(_first), do: nil

  defp projects(rows) do
    ids = for %{fact: %{project_id: "" <> _ = id}} <- rows, uniq: true, do: id
    Map.new(Repo.all(from p in Project, where: p.id in ^ids), &{&1.id, &1})
  end

  @doc "A row of `OnticWeb.MemoryFacts` as this machine sends it, for `rows/2` to read."
  @spec row_json(MemoryFacts.row(), Project.t() | nil) :: map()
  def row_json(%{fact: fact} = row, project) do
    fact
    |> Map.take(@fact)
    |> Map.merge(%{
      statement: row.statement,
      value: Facts.value(fact),
      kind: fact.subject.kind_key,
      project: project && project.name,
      domain: if(project, do: project.domain, else: fact.subject.domain),
      superseded: row.superseded,
      changed_by: row.changed_by,
      source_gone: fact.source_gone,
      needs_review: fact.needs_review,
      ended_there: fact.ended_there,
      acts: acts(fact),
      seen: fact.updated_at
    })
  end

  @doc "What the owner can do with `fact` from a linked machine, as `row_json/2` sends it."
  @spec taps(Fact.t()) :: map()
  def taps(fact), do: %{acts: acts(fact), seen: fact.updated_at, value: Facts.value(fact)}

  # Two values that disagree are settled on their own card, on Home.
  defp acts(fact) do
    conflict = if fact.status == :conflict, do: true
    change = if FactComponents.retract?(fact), do: [:correct, :retire], else: []

    if FactComponents.confirm?(%{fact: fact, conflict: conflict}),
      do: [:confirm | change],
      else: change
  end

  @doc """
  Does what the owner asked for from a linked machine: `ask` is confirm, correct with a `value`,
  retire, or undo of the `change` that one of these made. `seen` is the version of the fact that
  the page showed. A fact the link may not see reads as gone. Answers the change, for Undo.
  """
  @spec run(map(), LinkedProjects.domains()) ::
          {:ok, %{change: String.t()}} | {:error, String.t()}
  def run(%{"id" => id, "ask" => ask} = params, domains) when is_binary(id) do
    fact = if domains != [], do: MemoryFacts.get(id, LinkedProjects.only(domains))

    cond do
      fact == nil -> {:error, "That is not there any more."}
      ask == "undo" -> undo(fact, params["change"])
      not seen?(fact, params["seen"]) -> {:error, "That fact changed since. Look at it again."}
      true -> change(fact, ask, params)
    end
  end

  def run(_params, _domains), do: {:error, "Name a fact, and what to do."}

  defp seen?(fact, seen) do
    with true <- is_binary(seen),
         {:ok, seen, 0} <- DateTime.from_iso8601(seen),
         do: DateTime.compare(seen, fact.updated_at) == :eq,
         else: (_other -> false)
  end

  defp change(fact, "confirm", _params), do: done(Ontology.confirm(:owner, fact.id), fact)
  defp change(fact, "retire", _params), do: done(MemoryFacts.retire(fact), fact)

  defp change(fact, "correct", params) do
    case String.trim(text(params["value"], 10_000)) do
      "" -> {:error, "Write a value first."}
      value -> done(MemoryFacts.correct(fact, value), fact)
    end
  end

  defp change(_fact, _ask, _params), do: {:error, "#{Instances.name()} cannot do that."}

  # Only the last change of this very fact, so no other change can be named.
  defp undo(fact, change) do
    if is_binary(change) and change == Facts.last_change(fact.id),
      do: done(Ontology.undo(:owner, change), fact),
      else: {:error, "Undo did nothing because the item changed after that."}
  end

  defp done({:ok, _changed}, fact), do: {:ok, %{change: Facts.last_change(fact.id)}}

  defp done({:error, why}, _fact) when why in [:changed_since, :decision_changed, :unknown_fact],
    do: {:error, "That fact changed since. Look at it again."}

  defp done({:error, _why}, _fact), do: {:error, "#{Instances.name()} could not do that."}

  ## The machine that asks

  @doc "Every linked machine, with nil when it can be asked now, else why its facts are not here."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines("facts")

  @doc """
  One page of the facts of the machine `name`, or why there are none. With a `project` in `params`,
  its short name there, they are that project's, and with a `list` those of `answer_list/3`.
  """
  @spec read(String.t(), map()) ::
          {:ok, %{rows: [row()], next: String.t() | nil, about: String.t() | nil}}
          | {:error, String.t()}
  def read(name, params) do
    {project, params} = Map.pop(params, :project)
    params = Enum.reject(params, &(elem(&1, 1) in [nil, ""]))
    params = Enum.sort_by(params, &(elem(&1, 0) != :list))

    with domains when is_list(domains) <- domains(name, project),
         {:ok, body} <- ask(name, project, params) do
      {:ok, %{rows: rows(body["rows"], domains), next: body["next"], about: word(body["about"])}}
    else
      nil -> {:error, LinkedAsk.away(name, "facts")}
      {_gone, why} -> {:error, why}
    end
  end

  defp domains(name, nil), do: with(%{allowed_domains: domains} <- Shown.get(name), do: domains)
  defp domains(name, project), do: LinkedProjects.shown(name, project)

  defp ask(name, nil, params) do
    with {^name, nil} <- List.keyfind(machines(), name, 0),
         {:ok, body} <- LinkedAsk.get(name, @path, params) do
      {:ok, body}
    else
      nil -> {:error, LinkedAsk.away(name, "facts")}
      {^name, why} -> {:error, why}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, "facts")}
    end
  end

  defp ask(name, project, [{:list, _} | _] = params),
    do: LinkedProjects.ask(name, project, "list", "filtered lists", params)

  # An older Ontic does not know the filter, and would send the facts of every project.
  defp ask(name, project, params),
    do:
      LinkedProjects.ask(name, project, "facts", "facts, decisions and archived threads", params)

  @doc "Sends the owner's tap to the machine `name`, once. Answers the change, for Undo."
  @spec act(String.t(), map()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def act(name, params) do
    case LinkedAsk.post(name, @path, params) do
      {:ok, body} -> {:ok, body["change"]}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc "The rows that `row_json/2` made on another machine, as this one draws them."
  @spec rows(term(), [:work | :personal]) :: [row()]
  def rows(rows, domains) do
    rows =
      for %{"id" => id, "statement" => statement, "domain" => domain} = row <- List.wrap(rows),
          is_binary(id) and is_binary(statement),
          Enum.find(@domains, &(to_string(&1) == domain)) in domains do
        fact = LinkedAsk.struct_of(%Fact{id: id}, row, @fact -- [:id])

        %{
          fact: %{
            fact
            | source_gone: row["source_gone"] == true,
              needs_review: row["needs_review"] == true,
              ended_there: word(row["ended_there"])
          },
          statement: statement,
          value: text(row["value"], 10_000),
          kind: word(row["kind"]),
          subject: word(row["subject"]),
          project: word(row["project"]),
          superseded: word(row["superseded"]),
          changed_by: word(row["changed_by"]),
          acts: Enum.filter(@acts, &(to_string(&1) in List.wrap(row["acts"]))),
          seen: word(row["seen"])
        }
      end

    here = here(Enum.map(rows, & &1.fact.id))
    for row <- rows, do: Map.put(row, :here, here[row.fact.id])
  end

  defp word("" <> _ = word) when word != "", do: word
  defp word(_none), do: nil

  @doc "The refs on this machine of the facts `ids`: one of a project both keep has one id on both."
  @spec here([term()]) :: %{String.t() => String.t()}
  def here(ids) do
    ids = for id <- ids, {:ok, id} <- [Ecto.UUID.cast(id)], do: id

    Map.new(
      Repo.all(
        from f in Fact,
          where: f.id in ^ids and is_nil(f.retired_at) and f.status != :replaced,
          select: {f.id, f.ref}
      )
    )
  end
end
