defmodule Ontic.Bw.Linked do
  @moduledoc """
  What this machine tells a linked one about its boards (ontic.web.shell.req.linked_tickets):
  a page of the tickets of one domain, one ticket with its body, and its history. The caller
  has checked that the machine may read the domain. A board of the other domain is as
  unknown here as one that does not exist. `{:opened, domain}` instead of a domain is a link for
  `domain` that asks for the boards of the projects the owner opened to it with all of them
  (`Ontic.Projects.Shared.boards/1`), and for no other one.

  `OnticWeb.Peer.TicketsController` and `Ontic.Fleet.Line` answer with it, so it names
  nothing that holds a key.
  """
  alias Ontic.{Bw, Instances}
  alias Ontic.Bw.{Changes, Listing, Normalize, Store, Workbench}
  alias Ontic.Projects.{Lead, Repository, Shared}
  alias Ontic.Repos.GitMeta
  alias Ontic.Workers.Tickets

  require Logger

  @kinds ~w(tickets ticket ticket_history)
  @page 50
  @page_max 500
  @history 30
  @url_ms 1_000
  @row ~w(id title status type priority labels created updated_at defer_until)

  @type domain :: :work | :personal
  @type reach :: domain() | {:opened, domain()}

  @doc "The reads it answers, as both ways between machines name them."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  Answers one read:

    * `tickets`: the boards of the domain, and `limit` tickets after `offset` that match the
      filters, with the counts. `board` names one board. Without it the boards whose
      repository is in `held` stay out, since the asking machine has them too.
    * `ticket`: `id` on `board` with its body, or nil.
    * `ticket_history`: its last #{@history} changes.
  """
  @spec answer(String.t(), reach(), map()) :: {:ok, map()} | {:error, String.t()}
  def answer("tickets", domain, params) do
    boards = boards(domain)

    chosen =
      case params["board"] do
        slug when is_binary(slug) -> Enum.filter(boards, &(&1.slug == slug))
        _none -> not_held(boards, params["held"])
      end

    found = Listing.read(chosen, filters(params))
    offset = params["offset"] |> int(0) |> max(0)
    limit = params["limit"] |> int(@page) |> max(0) |> min(@page_max)
    rows = Enum.slice(found.rows, offset, limit)
    drawn = MapSet.new(rows, & &1.board.slug)

    {:ok,
     %{
       "boards" =>
         for board <- boards do
           json = board_json(board, domain)
           if board.slug in drawn, do: Map.put(json, "lead", lead(board, domain)), else: json
         end,
       "rows" => Enum.map(rows, &row_json/1),
       "total" => found.total,
       "closed" => found.closed,
       "types" => found.types,
       "labels" => found.labels
     }}
  end

  def answer("ticket", domain, params) do
    with {:ok, board, id, ticket} <- find(domain, params) do
      url =
        Task.Supervisor.async_nolink(Ontic.Search.Tasks, fn -> Bw.cached_url(board.path, id) end)

      with {:ok, ticket} <- whole(board, id, ticket) do
        {:ok,
         %{
           "board" => board_json(board, domain),
           "ticket" => Map.drop(ticket, ["search_text"]),
           "blockers" => Workbench.unresolved_blockers(board.path, ticket),
           "titles" => titles(board, ticket),
           "labels" => board.labels,
           "url" => heard(url)
         }}
      end
    end
  end

  def answer("ticket_history", domain, params) do
    with {:ok, board, id, _ticket} <- find(domain, params) do
      case Bw.history(:owner, board.path, id, limit: @history) do
        {:ok, history} -> {:ok, %{"history" => history}}
        {:error, _why} -> {:error, "The ticket's history could not be read."}
      end
    end
  end

  @doc """
  Makes a change of the owner that a linked machine sent: `act` as
  `Ontic.Bw.Changes.kind/1` names it, on `board` and, but for a new ticket, `id`, with the
  `params` of its form. Answers the ticket's `id`, and after a close or a reopen what Undo
  needs. An error is one sentence, and what bw printed stays in the log here.

  `sync_board` and `board_domain`, whose `params` say the domain `to` have, are of the board.
  """
  @spec change(reach(), map()) :: {:ok, map()} | {:error, String.t()}
  # A board of an opened project keeps its domain, since another one would close or open it.
  def change({:opened, _only}, %{"act" => "board_domain"}),
    do: {:error, "The domain of that board can only be changed on #{Instances.name()}."}

  def change(domain, %{"act" => act, "board" => slug} = request)
      when act in ["sync_board", "board_domain"] do
    case Enum.find(boards(domain), &(&1.slug == slug)) do
      nil -> {:error, "That board is not known on #{Instances.name()}."}
      board -> board |> change_board(act, request["params"]) |> board_changed(act)
    end
  end

  def change(domain, %{"act" => act, "board" => slug, "params" => %{} = params} = request) do
    with kind when kind != nil <- Changes.kind(act),
         %{path: path} <- Enum.find(boards(domain), &(&1.slug == slug)),
         true <- kind == :create or is_binary(request["id"]) do
      changed(kind, request["id"], Changes.run(kind, path, request["id"], params))
    else
      _unknown -> {:error, "That board or that change is not known on #{Instances.name()}."}
    end
  end

  def change(_domain, _request), do: {:error, "Name a board and a change."}

  defp change_board(%{path: path}, "sync_board", _params), do: Bw.sync(:owner, path, links: false)

  # The domain of a board in the configuration of this machine stands there.
  defp change_board(%{configured?: false, path: path}, "board_domain", %{"to" => to})
       when to in ["work", "personal"],
       do: Bw.set_board_domain(:owner, path, String.to_existing_atom(to))

  defp change_board(_board, _act, _params), do: {:error, "not a board the owner added"}

  defp board_changed({:ok, _done}, _act), do: {:ok, %{}}

  # What bw printed can name a folder here, so it stays in the log.
  defp board_changed({:error, why}, act) do
    Logger.warning("A linked machine's #{act} failed: #{inspect(why)}")
    what = if act == "sync_board", do: "sync that board", else: "change the domain of that board"
    {:error, "#{Instances.name()} could not #{what}. Its log says why."}
  end

  defp changed(:create, _id, {:ok, %{"id" => id}}), do: {:ok, %{"id" => id}}

  defp changed(:create, _id, {:error, {:partial_create, %{"id" => id}, why}}) do
    Logger.warning("Adding labels to a new ticket failed: #{inspect(why)}")
    {:ok, %{"id" => id, "labels_failed" => true}}
  end

  defp changed(_kind, id, {:ok, %{checkpoint: checkpoint, unblocked: unblocked}}),
    do: {:ok, %{"id" => id, "checkpoint" => checkpoint, "unblocked" => unblocked}}

  defp changed(:undo, id, {:error, :changed_since}),
    do: {:ok, %{"id" => id, "changed_since" => true}}

  defp changed(_kind, id, {:ok, _ticket}), do: {:ok, %{"id" => id}}

  defp changed(kind, _id, {:error, why}) do
    case Changes.refusal(kind, why) do
      nil ->
        Logger.warning("A linked machine's ticket #{kind} failed: #{inspect(why)}")
        {:error, "#{Instances.name()} could not make that change. Its log says why."}

      refusal ->
        {:error, refusal}
    end
  end

  @doc """
  The PM of the project `board` belongs to, by the name and the slug of its chat, or nil. A
  lead of the other domain keeps its name here.
  """
  @spec lead(map()) :: map() | nil
  def lead(board) do
    with %{} = project <- Tickets.board_project(board.path),
         %{name: name, slug: slug} <- Lead.chat_for(project, [board.domain]),
         do: %{"name" => name, "slug" => slug},
         else: (_none -> nil)
  end

  defp lead(%{path: path}, {:opened, only}) do
    with %{} = project <- Tickets.board_project(path),
         %{name: name, slug: slug} <- only |> Shared.with_link() |> Shared.lead(project),
         do: %{"name" => name, "slug" => slug},
         else: (_none -> nil)
  end

  defp lead(board, _domain), do: lead(board)

  @doc "The repositories of the boards here in `domain`, as `held` names them."
  @spec held(domain()) :: String.t()
  def held(domain),
    do: domain |> boards() |> Enum.map(&repository/1) |> Enum.reject(&is_nil/1) |> Enum.join(",")

  @doc "The boards here in `domains` but for those of the repositories that `held` names."
  @spec boards([domain()], String.t() | nil) :: [map()]
  def boards(domains, held), do: domains |> Enum.flat_map(&boards/1) |> not_held(held)

  defp boards({:opened, only}) do
    open =
      for {_id, boards} <- Shared.boards(only),
          %{domain: domain, path: path} <- boards,
          domain != only,
          do: path

    Enum.filter(Store.boards(), &(&1.path in open))
  end

  defp boards(domain), do: Enum.filter(Store.boards(), &(&1.domain == domain))

  defp not_held(boards, held) when held in [nil, ""], do: boards

  defp not_held(boards, held) when is_binary(held) do
    held = String.split(held, ",")
    Enum.reject(boards, &(repository(&1) in held))
  end

  defp not_held(boards, _unreadable), do: boards

  # A digest, so a repository the other machine does not have is not named to it.
  defp repository(board) do
    with {:ok, _dir, key} when is_binary(key) <- GitMeta.board_origin(board.path),
         true <- Repository.shared?(key) do
      :crypto.hash(:sha256, key) |> Base.url_encode64(padding: false)
    else
      _none -> nil
    end
  end

  defp find(domain, %{"board" => slug, "id" => id}) when is_binary(slug) and is_binary(id) do
    with %{} = board <- Enum.find(boards(domain), &(&1.slug == slug)),
         %{} = ticket <- Store.get_detail(board.path, id) do
      {:ok, board, id, ticket}
    else
      nil -> {:ok, %{"ticket" => nil}}
    end
  end

  defp find(_domain, _params), do: {:error, "Name a board and a ticket."}

  # A closed ticket is kept here without its body.
  defp whole(_board, _id, %{"body_loaded?" => true} = ticket), do: {:ok, ticket}

  defp whole(board, id, ticket) do
    case Bw.show(:owner, board.path, id, links: false) do
      {:ok, %{"id" => _id} = raw} ->
        {:ok,
         ticket
         |> Map.merge(Normalize.ticket(raw))
         |> Map.merge(Map.take(ticket, ~w(blocked_by blocks children parent)))
         |> Map.put("body_loaded?", true)}

      _failed ->
        {:error, "The ticket's description and comments could not be read."}
    end
  end

  defp titles(board, ticket) do
    ids =
      Workbench.blocker_ids(ticket) ++
        Enum.flat_map(~w(blocks children parent), &List.wrap(ticket[&1]))

    for id <- Enum.uniq(ids), found = Store.get_summary(board.path, id), into: %{} do
      {id, found["title"]}
    end
  end

  defp heard(task) do
    case Task.yield(task, @url_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, url}} -> url
      _bare_or_late -> nil
    end
  end

  # Where its domain cannot be changed from there it reads as one that is set here.
  defp board_json(board, {:opened, _only}),
    do: board |> Map.put(:configured?, true) |> board_json()

  defp board_json(board, _domain), do: board_json(board)

  defp board_json(board) do
    %{
      "slug" => board.slug,
      "name" => board.name,
      "domain" => board.domain,
      "state" => state(board.state),
      "configured" => board[:configured?] != false
    }
  end

  defp state(state) when state in [:cold, :active_ready], do: "loading"
  defp state(state) when state in [:error, :missing], do: "failed"
  defp state(_ready), do: "ready"

  defp row_json(%{board: board, ticket: ticket, blockers: blockers}),
    do: ticket |> Map.take(@row) |> Map.merge(%{"board" => board.slug, "blockers" => blockers})

  defp filters(params), do: params |> Map.take(Listing.filters()) |> Map.filter(&text?/1)
  defp text?({_key, value}), do: is_binary(value) and value != ""

  # A query carries digits and a question over the open line a number.
  defp int(n, _default) when is_integer(n), do: n

  defp int(text, default) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} -> n
      _other -> default
    end
  end

  defp int(_none, default), do: default
end
