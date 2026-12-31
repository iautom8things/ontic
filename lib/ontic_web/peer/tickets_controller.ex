defmodule OnticWeb.Peer.TicketsController do
  @moduledoc """
  The boards here for the owner on a linked machine (ontic.web.shell.req.linked_tickets):

    * `GET /peer/v1/operator/tickets` - a page of the tickets of one `domain`, with counts.
    * `GET /peer/v1/operator/tickets/one` - one ticket with its body.
    * `GET /peer/v1/operator/tickets/history` - its last changes.
    * `POST /peer/v1/operator/tickets/change` - one change of a ticket or a board, made as the owner.

  Each takes the `domain` it reads, which the link must serve. A link for one domain that gets all
  of the projects opened to it (ontic.access.req.shared_project) reads and changes their boards
  under the other one. `Ontic.Bw.Linked` names the other parameters and answers.
  """
  use OnticWeb, :controller

  alias Ontic.Bw.Linked
  alias Ontic.Instances
  alias OnticWeb.Peer.Scope

  def index(conn, params), do: read(conn, "tickets", params)
  def show(conn, params), do: read(conn, "ticket", params)
  def history(conn, params), do: read(conn, "ticket_history", params)

  # A board moves only to a domain that the link serves, so its owner can move it back from there.
  def change(conn, %{"act" => "board_domain", "params" => %{"to" => to}} = params) do
    case domain(conn, to) do
      {:ok, _served} -> answer(conn, params, &Linked.change/2)
      {:error, why} -> refuse(conn, why)
    end
  end

  def change(conn, params), do: answer(conn, params, &Linked.change/2)

  defp read(conn, kind, params), do: answer(conn, params, &Linked.answer(kind, &1, &2))

  defp answer(conn, params, run) do
    with {:ok, domain} <- domain(conn, params["domain"]),
         {:ok, answer} <- run.(domain, params) do
      json(conn, answer)
    else
      {:error, why} -> refuse(conn, why)
    end
  end

  defp refuse(conn, why), do: conn |> put_status(422) |> json(%{error: why})

  defp domain(conn, asked) do
    case Enum.find(conn.assigns.peer_domains, &(Atom.to_string(&1) == asked)) do
      nil ->
        opened(conn, asked)

      domain ->
        {:ok, domain}
    end
  end

  defp opened(conn, asked) do
    case {Scope.wide_reach(conn), asked} do
      {{:opened, :work} = reach, "personal"} ->
        {:ok, reach}

      {{:opened, :personal} = reach, "work"} ->
        {:ok, reach}

      _closed ->
        here = Instances.name()
        {:error, "#{here} does not let #{conn.assigns.peer_name} see those tickets."}
    end
  end
end
