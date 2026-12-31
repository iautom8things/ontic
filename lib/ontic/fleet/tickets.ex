defmodule Ontic.Fleet.Tickets do
  @moduledoc """
  The boards of the linked machines, for the owner's /tickets here
  (ontic.web.shell.req.linked_tickets).

  A machine this one is connected to is asked with the operator key, on
  `OnticWeb.Peer.TicketsController`'s routes. One that only connects to this machine is asked
  over the event stream it holds open here (`Ontic.Fleet.Line`). `Ontic.Bw.Linked` answers
  both over there, one domain at a time, and what a domain the link does not serve
  holds is dropped here too.
  """
  alias Ontic.{Bw, Instances}
  alias Ontic.Fleet.{Answer, Line, Peer, Reach, Remote, Shown, Store}

  @paths %{
    "tickets" => "/peer/v1/operator/tickets",
    "ticket" => "/peer/v1/operator/tickets/one",
    "ticket_history" => "/peer/v1/operator/tickets/history"
  }
  @wait_ms to_timeout(second: 5)
  @found 30
  @change "/peer/v1/operator/tickets/change"
  # A change waits its turn behind a sync of the board there.
  @change_ms to_timeout(second: 30)

  @typedoc """
  A linked machine, the domains it can be asked for and how it can be asked now. Those in `shared`
  its link does not serve: there it answers for the projects that the owner opened to this one.
  """
  @type machine :: %{
          name: String.t(),
          domains: [Bw.Linked.domain()],
          shared: [Bw.Linked.domain()],
          way: way(),
          changes?: boolean()
        }
  @type way :: :direct | :line | :offline | :outdated

  @typedoc "A board there. Its `slug` names the machine too, so it can stand in an address here."
  @type board :: %{
          slug: String.t(),
          name: String.t(),
          domain: Bw.Linked.domain(),
          machine: String.t(),
          changes?: boolean(),
          syncs?: boolean(),
          configured?: boolean(),
          domains: [Bw.Linked.domain()],
          way: way(),
          lead: map() | nil,
          state: String.t()
        }

  @doc "Every machine the owner linked for at least one domain."
  @spec machines() :: [machine()]
  def machines do
    for peer <- Shown.list(),
        peer.enabled or Instances.connects?(peer),
        peer.allowed_domains != [],
        way = way(peer),
        shared = shared(peer, way),
        # The open line carries reads only, so a machine that only connects here takes no change.
        do: %{
          name: peer.name,
          domains: peer.allowed_domains ++ shared,
          shared: shared,
          way: way,
          changes?: way == :direct
        }
  end

  # The other domain, when that machine opened projects of it to this one with their tickets. It is
  # a capability, since the link says it and not how new that Ontic is.
  defp shared(%{allowed_domains: [only]} = peer, :direct) do
    if get_in(peer, [:snapshot, "capabilities", "shared_tickets"]) == true,
      do: [if(only == :work, do: :personal, else: :work)],
      else: []
  end

  defp shared(_both, _way), do: []

  defp way(%{line: true} = peer), do: if(Line.open?(peer.name), do: :line, else: :offline)

  defp way(%{enabled: true, status: :online} = peer),
    do: if(Remote.current?(peer), do: :direct, else: :outdated)

  defp way(peer), do: if(Line.open?(peer.name), do: :line, else: :offline)

  @doc "How a board of `machine` is named in an address here."
  @spec slug(String.t(), String.t()) :: String.t()
  def slug(machine, board), do: machine <> "--" <> board

  @doc "The linked machine and the board there that `slug` names, or nil."
  @spec split(String.t() | nil) :: {String.t(), String.t()} | nil
  def split(slug) when is_binary(slug) do
    with [machine, board] when board != "" <- String.split(slug, "--", parts: 2),
         %{} <- Store.get(machine),
         do: {machine, board},
         else: (_local -> nil)
  end

  def split(_none), do: nil

  @doc """
  A page of the tickets of `domain` on `machine`: `rows` as `Ontic.Bw.Listing` has them, all
  `boards` there, `total`, `closed`, `types` and `labels`. `params` are those of
  `Ontic.Bw.Linked.answer/3`. An error is one sentence, and so is `{:refused, why}`: that
  machine answered that this one may not see them.
  """
  @spec list(machine(), Bw.Linked.domain(), map()) ::
          {:ok, map()} | {:refused, String.t()} | {:error, String.t()}
  def list(machine, domain, params) do
    params = if params["board"], do: params, else: Map.put(params, "held", Bw.Linked.held(domain))

    with {:ok, %{"boards" => boards, "rows" => rows, "total" => total, "closed" => closed} = page}
         when is_list(boards) and is_list(rows) <- ask(machine, domain, "tickets", params) do
      boards = for %{} = json <- boards, board = board(machine, domain, json), do: board
      by_slug = Map.new(boards, &{&1.slug, &1})

      rows =
        for %{"id" => id, "board" => slug} = row when is_binary(id) <- rows,
            board = by_slug[slug(machine.name, slug)] do
          {blockers, ticket} = Map.pop(row, "blockers", [])
          ticket = ticket |> Map.delete("board") |> Map.put_new("labels", [])
          %{board: board, ticket: ticket, blockers: blockers}
        end

      {:ok,
       %{
         boards: boards,
         rows: rows,
         total: total,
         closed: closed,
         types: page["types"] || [],
         labels: page["labels"] || []
       }}
    else
      {:ok, _unreadable} -> {:error, unreadable(machine.name)}
      {:refused, why} -> {:refused, why}
      {:error, why} -> {:error, why}
    end
  end

  @doc "The first tickets on `board` there, open or not, whose id or title holds `query`."
  @spec search(board(), String.t()) :: {:ok, [map()]} | {:error, String.t()}
  def search(%{machine: name, domain: domain} = board, query) do
    {^name, there} = split(board.slug)

    params = %{
      "board" => there,
      "q" => query,
      "offset" => 0,
      "status" => "all",
      "sort" => "title",
      "limit" => @found
    }

    with %{} = machine <- Enum.find(machines(), &(&1.name == name)),
         {:ok, page} <- list(machine, domain, params) do
      {:ok, Enum.map(page.rows, & &1.ticket)}
    else
      nil -> {:error, words(name, :offline)}
      {_refused, why} -> {:error, why}
    end
  end

  @doc """
  One ticket there with its body: its `board`, `ticket`, open `blockers`, the `titles` of
  the tickets it names and its GitHub `url`. Nil when no board the link serves holds it.
  """
  @spec get(machine(), String.t(), String.t()) :: {:ok, map() | nil} | {:error, String.t()}
  def get(machine, board, id) do
    first(machine, "ticket", board, id, fn
      domain, %{"ticket" => %{} = ticket, "board" => %{} = json} = found ->
        %{
          board: board(machine, domain, json),
          ticket: Map.put_new(ticket, "labels", []),
          blockers: found["blockers"] || [],
          titles: found["titles"] || %{},
          labels: found["labels"] || [],
          url: found["url"]
        }

      _domain, _none ->
        nil
    end)
  end

  @doc "The last changes of a ticket there."
  @spec history(machine(), String.t(), String.t()) :: {:ok, [map()] | nil} | {:error, String.t()}
  def history(machine, board, id),
    do: first(machine, "ticket_history", board, id, fn _domain, found -> found["history"] end)

  @doc """
  Makes a change on `board` there as the owner: `kind`, `id` and `params` as
  `Ontic.Bw.Changes.run/4` takes them, and it answers as that does. `:sync_board` and
  `:board_domain` (`params` with `to`) are of the board and take no `id`. It is sent once and never
  again by itself. `{:error, {:linked, sentence}}` says why it was not made, or that nobody
  knows whether it was.
  """
  @spec change(board(), atom(), String.t() | nil, map()) :: {:ok, map()} | {:error, term()}
  def change(%{machine: name} = board, kind, id, params) do
    {^name, there} = split(board.slug)
    body = %{act: kind, domain: board.domain, board: there, id: id, params: params}

    with {:ok, req} <- Peer.rpc(name),
         {:ok, done} <-
           req
           |> Req.post(url: @change, json: body, redirect: false, receive_timeout: @change_ms)
           |> answer() do
      changed(done)
    else
      {:refused, why} -> {:error, {:linked, Answer.named(why, name)}}
      {:error, why} when is_binary(why) -> {:error, {:linked, Answer.named(why, name)}}
      {:error, why} -> {:error, {:linked, unsure(name, why)}}
    end
  end

  defp changed(%{"labels_failed" => true, "id" => id}),
    do: {:error, {:partial_create, %{"id" => id}, "The labels were not added."}}

  defp changed(%{"changed_since" => true}), do: {:error, :changed_since}

  defp changed(%{"checkpoint" => checkpoint, "unblocked" => unblocked}),
    do: {:ok, %{checkpoint: checkpoint, unblocked: unblocked}}

  defp changed(done), do: {:ok, done}

  defp unsure(name, :outdated), do: no_changes(%{machine: name, way: :outdated})

  defp unsure(name, _no_answer) do
    "#{name} did not answer. The change may be there already, so look at the ticket " <>
      "before you try again."
  end

  # An address does not say the domain of its board, so each one the link serves is asked.
  defp first(machine, kind, board, id, read) do
    Enum.reduce_while(machine.domains, {:ok, nil}, fn domain, none ->
      case ask(machine, domain, kind, %{"board" => board, "id" => id}) do
        {:ok, found} -> if it = read.(domain, found), do: {:halt, {:ok, it}}, else: {:cont, none}
        {_refused, why} -> {:halt, {:error, why}}
      end
    end)
  end

  defp board(machine, domain, %{"slug" => slug, "name" => name} = json)
       when is_binary(slug) and is_binary(name) do
    if json["domain"] == Atom.to_string(domain) do
      %{
        slug: slug(machine.name, slug),
        name: "#{name} on #{machine.name}",
        domain: domain,
        machine: machine.name,
        changes?: machine.changes?,
        # An older Ontic does not say how the board came there, and takes no change of a board.
        syncs?: machine.changes? and is_boolean(json["configured"]),
        configured?: json["configured"] != false,
        domains: machine.domains -- machine.shared,
        way: machine.way,
        lead: json["lead"],
        state: json["state"]
      }
    end
  end

  defp board(_machine, _domain, _unreadable), do: nil

  defp ask(%{name: name, way: :direct}, domain, kind, params) do
    with {:ok, req} <- Peer.rpc(name) do
      req
      |> Req.get(
        url: @paths[kind],
        params: Map.put(params, "domain", domain),
        redirect: false,
        receive_timeout: @wait_ms
      )
      |> answer()
    end
    |> worded(name)
  end

  defp ask(%{name: name, way: :line}, domain, kind, params) do
    case Line.ask(name, domain, {kind, params}, @wait_ms) do
      {:ok, 200, body} -> {:ok, body}
      {:ok, status, %{"error" => why}} when is_binary(why) -> {said(status), why}
      {:ok, _status, _body} -> {:error, :unreadable}
      {:error, why} -> {:error, why}
    end
    |> worded(name)
  end

  defp ask(%{name: name, way: way}, _domain, _kind, _params), do: {:error, words(name, way)}

  defp answer({:ok, %Req.Response{status: status, body: body} = response}) do
    case {status, decode(body)} do
      {200, %{} = body} -> {:ok, body}
      {status, %{"error" => why}} when is_binary(why) -> {said(status), why}
      {404, _no_route} -> {:error, :outdated}
      {status, _none} when status in [502, 503] -> {:error, :offline}
      {504, _none} -> {:error, :late}
      {status, _none} when status >= 500 -> {:error, Answer.words(response)}
      _other -> {:error, :unreadable}
    end
  end

  defp answer({:error, %{reason: :timeout}}), do: {:error, :late}
  defp answer({:error, _dropped}), do: {:error, :offline}

  # What a fault says of itself is no refusal.
  defp said(status), do: if(status < 500, do: :refused, else: :error)

  defp decode(%{} = body), do: body

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _why} -> nil
    end
  end

  defp worded({:error, why}, name) when is_atom(why), do: {:error, words(name, why)}
  defp worded({:error, why}, name) when is_binary(why), do: {:error, Answer.named(why, name)}
  defp worded({:refused, why}, name), do: {:refused, Answer.named(why, name)}
  defp worded(answer, _name), do: answer

  @doc "Why the boards of the machine `name` are not shown."
  @spec words(String.t(), atom()) :: String.t()
  def words(name, :offline), do: "#{name} is offline, so its tickets do not show."

  def words(name, :outdated),
    do: "#{name} runs an older Ontic, which cannot show its tickets here. Update it there."

  def words(name, :late), do: "#{name} did not answer in time, so its tickets do not show."
  def words(name, _unreadable), do: unreadable(name)

  @doc "Why the tickets of `board` cannot be changed from here."
  @spec no_changes(board()) :: String.t()
  def no_changes(%{machine: name, way: :line}) do
    "Change this ticket on #{name}. That machine cannot be reached from here."
  end

  def no_changes(%{machine: name}),
    do:
      Reach.no_acts(
        name,
        "#{name} runs an older Ontic, which takes no changes from here. Update it there."
      )

  @doc "Why `board` cannot be synced from here, or nil when it can."
  @spec no_sync(board()) :: String.t() | nil
  def no_sync(%{syncs?: true}), do: nil

  def no_sync(%{machine: name, way: :direct}),
    do:
      Reach.no_acts(
        name,
        "#{name} runs an older Ontic, so sync this board there. Update it to do it from here."
      )

  def no_sync(%{machine: name}),
    do:
      "#{name} only connects to this machine and takes no change over that, so sync this board there."

  defp unreadable(name), do: "#{name} answered in a way Ontic could not read."
end
