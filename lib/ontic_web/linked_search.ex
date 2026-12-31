defmodule OnticWeb.LinkedSearch do
  @moduledoc """
  The agents, tickets, facts and sessions of linked machines in Cmd K
  (ontic.web.shell.req.palette_linked_names).

  `OnticWeb.Peer.SearchController` answers with `answer/2`: what `Ontic.Search` finds there, the
  first few of each kind, as far as the link sees them. Each kind goes by the rule of its own
  page: `OnticWeb.LinkedAgents`, `Ontic.Bw.Linked`, `OnticWeb.MemoryFacts` and
  `OnticWeb.Peer.Scope.sessions/2`. `read/3` asks from the other side, each machine once and all at
  the same time.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Bw, Repo, Search}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.{Shown, Tickets}
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.Shared
  alias OnticWeb.{LinkedAgents, LinkedAsk, MemoryFacts, TicketComponents}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ProjectLive.Facts

  @path "/peer/v1/operator/search"
  @what "agents, tickets, facts and sessions"
  @domains [:work, :personal]
  @harnesses [:claude, :codex, :antigravity, :grok]
  @each 5
  # A link for one domain leaves some of what was found out, so more is looked at.
  @looked_at 60

  @type focus :: :all | :work | :personal
  @type row :: %{
          kind: :agent | :ticket | :fact | :session,
          instance: String.t(),
          id: String.t(),
          label: String.t(),
          path: String.t(),
          domain: :work | :personal | nil,
          project: String.t() | nil,
          agent: Agent.t() | nil,
          harness: atom(),
          board: String.t() | nil
        }

  ## The machine that answers

  @doc """
  What `q` finds here for the link of `conn`. `focus` narrows a link for both domains to one, as
  if it served that one alone. `held` names the boards the other machine has itself.
  """
  @spec answer(Plug.Conn.t(), map()) :: map()
  def answer(conn, params) do
    served = Enum.uniq(conn.assigns.peer_domains)
    query = if is_binary(params["q"]), do: String.slice(params["q"], 0, 200), else: ""

    case Enum.filter(served, &(params["focus"] in [nil, "", to_string(&1)])) do
      [] ->
        %{"agents" => [], "tickets" => [], "facts" => [], "sessions" => []}

      domains ->
        opened = if params["focus"] in [nil, ""], do: opened(conn), else: []
        conn = Plug.Conn.assign(conn, :peer_domains, domains)
        found(conn, query, Bw.Linked.boards(domains ++ opened, params["held"]))
    end
  end

  # The boards of projects opened with all of them are of the other domain, so a focus leaves them out.
  defp opened(conn), do: for({:opened, _only} = reach <- [Scope.wide_reach(conn)], do: reach)

  defp found(conn, query, boards) do
    only = Scope.one(conn)

    found =
      Search.search(query, only: [:agents, :tickets, :facts, :sessions], limit: @looked_at)

    %{
      "agents" => agents(found.agents, only),
      "tickets" => tickets(found.tickets, boards, only),
      "facts" => facts(found.facts, only),
      "sessions" => sessions(conn, found.sessions)
    }
  end

  defp agents([], _only), do: []

  defp agents(agents, only) do
    seen =
      for %{"shared" => shared} = row when shared != true <- list(only), do: {row["slug"], row}

    seen = Map.new(seen)

    first(
      for %{slug: slug} <- agents, row = seen[slug] do
        row
        |> Map.take(~w(slug name icon_shape icon_hue domain))
        |> Map.put("project", row["project"]["name"])
      end
    )
  end

  defp list(only),
    do: for(row <- LinkedAgents.list(only)["agents"], do: Map.put_new(row, "shared", false))

  defp tickets(tickets, boards, only) do
    boards = MapSet.new(boards, & &1.path)

    first(
      for {board, ticket} <- tickets, board.path in boards do
        %{
          "id" => ticket["id"],
          "title" => ticket["title"],
          "board" => board.slug,
          "name" => board.name,
          "domain" => board.domain,
          "shared" => only != nil and board.domain != only
        }
      end
    )
  end

  defp facts([], _only), do: []

  defp facts(facts, only) do
    seen = facts |> Enum.map(fn {fact, _project} -> fact.id end) |> MemoryFacts.seen(only)
    labels = Facts.labels()

    first(
      for {fact, project} <- facts, fact.id in seen do
        %{
          "id" => fact.id,
          "ref" => fact.ref,
          "statement" => Facts.statement(fact, labels),
          "decision" => fact.subject.kind_key == "decision",
          "project" => project.name,
          "domain" => project.domain
        }
      end
    )
  end

  defp sessions(conn, sessions) do
    seen = conn |> Scope.sessions(Enum.map(sessions, & &1.session)) |> MapSet.new(& &1.id)
    # An agent of a project the link may not see can run a session that it does see. It is found
    # by that agent's name, so it stays out.
    unnamed = Shared.unnamed(Scope.one(conn), for(%{agent: %{id: id}} <- sessions, do: id))

    first(
      for %{session: session, agent: agent, worker: worker} <- sessions,
          session.id in seen and (agent == nil or agent.id not in unnamed) do
        %{
          "id" => session.id,
          "name" => (worker && worker.title) || (agent && agent.name),
          "at" => session.started_at || session.inserted_at,
          "harness" => session.harness,
          "domain" => session.domain
        }
      end
    )
  end

  defp first(rows), do: Enum.take(rows, @each)

  ## The machine the owner looks from

  @doc """
  What the machines `names` find for `query` under `focus`, the best two of each kind first, and
  a sentence for each one that did not answer.
  """
  @spec read([String.t()], String.t(), focus()) :: {[row()], [String.t()]}
  def read(names, query, focus) do
    machines =
      for {name, why} <- LinkedAsk.machines(@what),
          name in names,
          do: {name, why}

    params = [q: query, held: held(focus)]
    params = if focus == :all, do: params, else: [{:focus, focus} | params]

    answers =
      machines
      |> Task.async_stream(&ask(&1, params), max_concurrency: 8, timeout: :infinity)
      |> Enum.map(fn {:ok, answer} -> answer end)

    rows = for({:ok, rows} <- answers, row <- rows, do: row) |> only_there()
    {in_turn(rows), for({:error, why} <- answers, do: why)}
  end

  # The best two of each kind, then the rest, so a kind with many rows hides none of the others.
  defp in_turn(rows) do
    {best, rest} =
      [:agent, :ticket, :fact, :session]
      |> Enum.map(fn kind -> rows |> Enum.filter(&(&1.kind == kind)) |> by_place() end)
      |> Enum.map(&Enum.split(&1, 2))
      |> Enum.unzip()

    Enum.concat(best ++ rest)
  end

  # The first row of every machine, then the second.
  defp by_place(rows) do
    rows
    |> Enum.group_by(& &1.instance)
    |> Enum.flat_map(fn {_machine, rows} -> Enum.with_index(rows) end)
    |> Enum.sort_by(fn {_row, place} -> place end)
    |> Enum.map(fn {row, _place} -> row end)
  end

  defp held(:all), do: @domains |> Enum.map(&Bw.Linked.held/1) |> Enum.join(",")
  defp held(domain), do: Bw.Linked.held(domain)

  defp ask({_name, why}, _params) when is_binary(why), do: {:error, why}

  defp ask({name, nil}, params) do
    case LinkedAsk.get(name, @path, params) do
      {:ok, body} -> {:ok, rows(name, body)}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, @what)}
    end
  end

  # What a domain that the link does not serve holds is dropped here too, but for a ticket of a
  # project that the machine shares as a whole.
  defp rows(name, body) do
    served = with %{allowed_domains: domains} <- Shown.get(name), do: domains, else: (_ -> [])

    for {kind, key} <- [agent: "agents", ticket: "tickets", fact: "facts", session: "sessions"],
        %{} = json <- List.wrap(body[key]),
        %{} = row <- [row(kind, name, json)],
        row.domain == nil or row.domain in served or (kind == :ticket and json["shared"] == true) do
      Map.merge(
        %{kind: kind, instance: name, project: nil, agent: nil, harness: nil, board: nil},
        row
      )
    end
  end

  defp row(:agent, name, %{"slug" => "" <> _ = slug, "name" => "" <> _ = label} = json) do
    agent = LinkedAsk.struct_of(%Agent{}, json, [:slug, :name, :icon_shape, :icon_hue])

    %{
      id: slug,
      label: label,
      path: "/instances/#{URI.encode(name)}/agents/#{URI.encode(slug)}",
      agent: agent,
      project: text(json["project"]),
      domain: domain(json)
    }
  end

  defp row(:ticket, name, %{"id" => "" <> _ = id, "board" => "" <> _ = board} = json) do
    %{
      id: id,
      label: TicketComponents.ticket_title(json),
      path: TicketComponents.ticket_index_path(%{}, {Tickets.slug(name, board), id}),
      board: text(json["name"]) || board,
      domain: domain(json)
    }
  end

  defp row(:fact, name, %{"id" => "" <> _ = id, "ref" => "" <> _ = ref} = json) do
    tab = if json["decision"] == true, do: "decisions", else: "facts"

    %{
      id: id,
      label: text(json["statement"]) || ref,
      path: "/memory?" <> URI.encode_query(instance: name, tab: tab, q: ref),
      project: text(json["project"]),
      domain: domain(json)
    }
  end

  defp row(:session, name, %{"id" => "" <> _ = id} = json) do
    at = with "" <> _ = at <- json["at"], {:ok, at, _} <- DateTime.from_iso8601(at), do: at
    time = if is_struct(at, DateTime), do: Ontic.Stamp.stamp(at)

    %{
      id: id,
      label: [text(json["name"]), time] |> Enum.reject(&is_nil/1) |> Enum.join(", "),
      path: "/instances/#{URI.encode(name)}/sessions/#{id}",
      harness: Enum.find(@harnesses, &(to_string(&1) == json["harness"])),
      domain: domain(json)
    }
  end

  defp row(_kind, _name, _unknown), do: nil

  # A fact that this machine has too stands under Facts, and one of two others once.
  defp only_there(rows) do
    ids = for %{kind: :fact, id: id} <- rows, {:ok, id} <- [Ecto.UUID.cast(id)], do: id
    here = if ids == [], do: [], else: Repo.all(from f in Fact, where: f.id in ^ids, select: f.id)

    rows
    |> Enum.reject(&(&1.kind == :fact and &1.id in here))
    |> Enum.uniq_by(&if(&1.kind == :fact, do: &1.id, else: {&1.kind, &1.instance, &1.id}))
  end

  defp domain(json), do: Enum.find(@domains, &(to_string(&1) == json["domain"]))

  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil
end
