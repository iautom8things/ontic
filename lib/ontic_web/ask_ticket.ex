defmodule OnticWeb.AskTicket do
  @moduledoc """
  What `OnticWeb.AskSheet` asks about a ticket, and who answers: the worker that works or
  worked on it, else the PM of its board's project, else the Operator, on the machine that
  has the board. While the worker runs, the Operator answers for it.

  A list draws many tickets, so a row says only which ticket it is. `receiver/1` finds the
  agent when the window opens.
  """
  alias Ontic.{Bw, Repo}
  alias Ontic.Bw.{Store, TicketKey}
  alias Ontic.Fleet.{Remote, Tickets}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker
  alias OnticWeb.{AskOperator, TicketComponents}

  @running ~w(starting running)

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
      %Worker{session_id: "" <> _ = session, ticket_ref: ref} = worker ->
        worker = to(worker.title || id, ref)
        if running?(session), do: AskOperator.for_worker(%{"ref" => ref}) || worker, else: worker

      _not_here ->
        if worker = Remote.live_worker(id, board: board.path),
          do: there(worker),
          else: Bw.Linked.lead(board) || AskOperator.receiver() || %{}
    end
  end

  defp there(machine, id, lead) do
    worker =
      Enum.find(
        Remote.workers(),
        &(&1.instance == machine and &1.ticket_id == id and is_binary(&1.session_id))
      )

    case {worker, lead} do
      {%{}, _lead} -> there(worker)
      {nil, %{"name" => name, "slug" => slug}} -> to(name, slug, machine)
      {nil, _none} -> AskOperator.receiver(machine) || %{}
    end
  end

  defp there(%{ref: ref, instance: machine} = worker) do
    asked =
      worker.state in @running && AskOperator.for_worker(%{"ref" => ref, "instance" => machine})

    asked || to(worker.title, ref, machine)
  end

  defp running?(session),
    do:
      match?(
        %Session{status: status} when status in [:starting, :running],
        Repo.get(Session, session)
      )

  defp to(name, slug), do: %{"name" => name, "slug" => slug}
  defp to(name, slug, machine), do: Map.put(to(name, slug), "instance", machine)
end
