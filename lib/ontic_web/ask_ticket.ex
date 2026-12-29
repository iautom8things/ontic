defmodule OnticWeb.AskTicket do
  @moduledoc """
  What `OnticWeb.AskSheet` asks about a ticket, and who answers: the agent that works or
  worked on it, else the PM of its board's project, else the Operator, on the machine that
  has the board.

  A list draws many tickets, so a row says only which ticket it is. `receiver/1` finds the
  agent when the window opens.
  """
  alias Ontic.{Bw, Operator}
  alias Ontic.Bw.{Store, TicketKey}
  alias Ontic.Fleet.{Remote, Tickets}
  alias Ontic.Workers.Worker
  alias OnticWeb.TicketComponents

  @doc "The subject for `ticket` on `board`, with `blockers`, the ids it waits for."
  @spec subject(map(), map(), [String.t()]) :: map()
  def subject(ticket, board, blockers) do
    id = ticket["id"]

    %{
      about: "ticket " <> id,
      title: ticket["title"],
      hint: hint(ticket["status"], blockers),
      facts:
        ["State: " <> TicketComponents.status_word(ticket["status"])] ++
          if(blockers == [], do: [], else: ["Waits for: " <> Enum.join(blockers, ", ")]),
      goes: "Its state and what its row shows go along.",
      ticket: %{board: board.slug, id: id, lead: board[:lead]}
    }
  end

  defp hint("closed", _blockers), do: "What did this change?"
  defp hint(_open, [_ | _]), do: "What is holding this up?"
  defp hint("in_progress", _none), do: "How is this going?"
  defp hint(_open, _none), do: "What is this about?"

  @doc "Who answers for the ticket a subject names, as the window keeps it, or an empty map."
  @spec receiver(map() | nil) :: map()
  def receiver(%{"board" => slug, "id" => id} = ticket) when is_binary(slug) and is_binary(id) do
    case Tickets.split(slug) do
      {machine, _board} -> there(machine, id, ticket["lead"])
      nil -> here(Enum.find(Store.boards(), &(&1.slug == slug)), id)
    end
  end

  def receiver(_none), do: %{}

  defp here(nil, _id), do: %{}

  defp here(board, id) do
    case TicketKey.worker(board.path, id) do
      %Worker{session_id: "" <> _} = worker ->
        to(worker.title || id, worker.ticket_ref)

      _not_here ->
        if worker = Remote.live_worker(id, board: board.path),
          do: to(worker.title, worker.ref, worker.instance),
          else: Bw.Linked.lead(board) || operator()
    end
  end

  defp there(machine, id, lead) do
    worker =
      Enum.find(
        Remote.workers(),
        &(&1.instance == machine and &1.ticket_id == id and is_binary(&1.session_id))
      )

    case {worker, lead} do
      {%{title: title, ref: ref}, _lead} -> to(title, ref, machine)
      {nil, %{"name" => name, "slug" => slug}} -> to(name, slug, machine)
      {nil, _none} -> operator(machine)
    end
  end

  defp operator do
    case Operator.agent() do
      %{name: name, slug: slug} -> to(name, slug)
      nil -> %{}
    end
  end

  # Its snapshot does not say which agent is its Operator. One that has both slugs kept the
  # new one for an agent of the owner's, and the Operator is at the old one (`Ontic.Operator`).
  defp operator(machine) do
    agents = for agent <- Remote.agents(), agent.instance == machine, do: agent

    Enum.find_value(Enum.reverse(Operator.slugs()), %{}, fn slug ->
      with %{name: name} <- Enum.find(agents, &(&1.slug == slug)), do: to(name, slug, machine)
    end)
  end

  defp to(name, slug), do: %{"name" => name, "slug" => slug}
  defp to(name, slug, machine), do: Map.put(to(name, slug), "instance", machine)
end
