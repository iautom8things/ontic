defmodule Ontic.Bw.Linked do
  @moduledoc """
  What this machine tells a linked one about its boards (ontic.web.shell.req.linked_tickets):
  a page of the tickets of one domain, one ticket with its body, and its history. The caller
  has checked that the machine may read the domain. A board of the other domain is as
  unknown here as one that does not exist.

  `OnticWeb.Peer.TicketsController` and `Ontic.Fleet.Line` answer with it, so it names
  nothing that holds a key.
  """
  alias Ontic.Bw
  alias Ontic.Bw.{Listing, Normalize, Store, Workbench}
  alias Ontic.Projects.Repository
  alias Ontic.Repos.GitMeta

  @kinds ~w(tickets ticket ticket_history)
  @page 50
  @page_max 500
  @history 30
  @url_ms 1_000
  @row ~w(id title status type priority labels created updated_at)

  @type domain :: :work | :personal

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
  @spec answer(String.t(), domain(), map()) :: {:ok, map()} | {:error, String.t()}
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

    {:ok,
     %{
       "boards" => Enum.map(boards, &board_json/1),
       "rows" => found.rows |> Enum.slice(offset, limit) |> Enum.map(&row_json/1),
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
           "board" => board_json(board),
           "ticket" => Map.drop(ticket, ["search_text"]),
           "blockers" => Workbench.unresolved_blockers(board.path, ticket),
           "titles" => titles(board, ticket),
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

  @doc "The repositories of the boards here in `domain`, as `held` names them."
  @spec held(domain()) :: String.t()
  def held(domain),
    do: domain |> boards() |> Enum.map(&repository/1) |> Enum.reject(&is_nil/1) |> Enum.join(",")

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

  defp board_json(board) do
    %{
      "slug" => board.slug,
      "name" => board.name,
      "domain" => board.domain,
      "state" => state(board.state)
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
