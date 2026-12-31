defmodule OnticWeb.LinkedTimeline do
  @moduledoc """
  The Timeline of a project on a linked machine (ontic.web.project.req.linked_timeline).

  `OnticWeb.Peer.ProjectController` answers with `answer/3`, in the domains the link serves.
  `read/3` asks it from the other side. It goes by a count from the newest change, so nothing is
  kept between two pages on either machine.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Ontology.Timeline
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias OnticWeb.{LinkedMemory, LinkedProjects}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ProjectLive.Facts
  alias OnticWeb.ProjectLive.Timeline, as: Rows

  @step 40
  @most 400
  @marks ~w(unreviewed conflict gone replaced changed)a
  @kinds ~w(decision fact_change)a
  @actions ~w(confirmed undid)a

  @type found :: %{entries: [{String.t(), map()}], more?: boolean(), older?: boolean()}

  @doc "How many more changes Show earlier asks for."
  def step, do: @step

  @doc "The most changes one page shows. The older ones are on the other machine."
  def most, do: @most

  ## The machine that answers

  @doc """
  The newest `count` changes of the project `slug` here for a link that serves `domains`, with the
  owner's last visit to it. Over a link for one domain nothing tells of the other: no fact about a
  thing of it, no agent's name and no visit to a conversation of it.
  """
  @spec answer(String.t(), term(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer(slug, count, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      only = with [only] <- Enum.uniq(domains), do: only, else: (_both -> nil)
      opts = [limit: count(count), last_visit_at: nil, only: only]
      page = Timeline.page(project, opts)
      labels = Facts.labels()

      {:ok,
       %{
         "entries" =>
           for(%{fact: _} = entry <- page.entries, do: entry_json(entry, labels, only)),
         "more" => page.before != nil,
         "visit" => visit(project.id, only)
       }}
    end
  end

  defp count(text) when is_binary(text) do
    case Integer.parse(text) do
      {count, ""} -> count |> max(1) |> min(@most)
      _other -> @step
    end
  end

  defp count(_none), do: @step

  defp entry_json(entry, labels, only) do
    row = Rows.row(entry, labels)
    {by, name} = actor(entry, only)

    row
    |> Map.take([:id, :kind, :at, :action, :ref, :statement, :marks])
    |> Map.merge(%{fact: entry.fact.id, by: by, name: name})
  end

  defp actor(%{actor: :owner}, _only), do: {"owner", nil}
  defp actor(%{actor: :system, actor_name: name}, _only), do: {"system", name}
  defp actor(_agent, only) when only != nil, do: {"agent", nil}
  defp actor(%{actor_name: name}, _both), do: {"agent", name}

  defp visit(project_id, nil), do: Timeline.last_visit(project_id)

  # A session can belong to a thread that moved to the other domain since.
  defp visit(project_id, only) do
    visited =
      Repo.all(
        from s in Session,
          where: s.project_id == ^project_id and not is_nil(s.last_visit_at),
          order_by: [desc: s.last_visit_at],
          limit: 200
      )

    with [newest | _] <- Scope.of_domain(visited, only),
         do: newest.last_visit_at,
         else: ([] -> nil)
  end

  ## The machine that asks

  @doc "The newest `count` changes of project `slug` of the machine `name`, as the page draws them."
  @spec read(String.t(), String.t(), pos_integer()) ::
          {:ok, found()} | {:gone, String.t()} | {:error, String.t()}
  def read(name, slug, count) do
    with {:ok, json} <-
           LinkedProjects.ask(name, slug, "timeline", "Timeline entries", count: count) do
      entries = for row <- List.wrap(json["entries"]), entry = entry(row), do: entry
      here = LinkedMemory.here(for entry <- entries, do: entry.fact)
      entries = for entry <- entries, do: Map.put(entry, :here, here[entry.fact])
      more? = json["more"] == true

      {:ok,
       %{
         entries:
           for(
             row <- Timeline.decorate(entries, time(json["visit"]), more?),
             row = Map.put_new_lazy(row, :id, fn -> Rows.row(row, %{}).id end),
             do: {row.id, row}
           ),
         more?: more? and count < @most,
         older?: more? and count >= @most
       }}
    end
  end

  defp entry(%{"id" => "" <> id, "statement" => "" <> statement, "ref" => "" <> ref} = row) do
    kind = known(row["kind"], @kinds)
    at = time(row["at"])

    if kind && at do
      {actor, name} = who(row["by"], row["name"])

      %{
        id: id,
        kind: kind,
        at: at,
        action: known(row["action"], @actions),
        actor: actor,
        actor_name: name,
        fact: row["fact"],
        ref: ref,
        statement: statement,
        marks: Enum.filter(@marks, &(to_string(&1) in List.wrap(row["marks"])))
      }
    end
  end

  defp entry(_unknown), do: nil

  defp who("owner", _name), do: {:owner, "You"}
  defp who("system", name), do: {:system, word(name) || "Ontic"}
  defp who(_agent, name), do: {:remote, word(name) || "An agent"}

  defp word("" <> _ = word) when word != "", do: word
  defp word(_none), do: nil

  # A newer Ontic can say what this one does not know.
  defp known(word, all), do: Enum.find(all, &(to_string(&1) == word))

  defp time("" <> _ = text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _other -> nil
    end
  end

  defp time(_none), do: nil
end
