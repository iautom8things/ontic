defmodule OnticWeb.Peer.StudioController do
  @moduledoc """
  The experiments here for the owner on a linked machine (ontic.studio.linked):

    * `GET /peer/v1/operator/experiments` - one `page`: index, show with an `id`, or pair with
      an `id`, a `task` and `n`.
    * `POST /peer/v1/operator/experiments` - one tap on an experiment `id`: `ask` step or place
      (ontic.studio.linked_runs), over a link that sees all of this machine. Such a link also reads
      the page new, with an `agent`, and sends plan, add_folder and remove_folder for that agent
      (ontic.studio.linked_change).

  `OnticWeb.LinkedEvals` reads and acts. Trials that a linked machine runs here are
  `OnticWeb.Peer.EvalsController`.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedEvals

  plug OnticWeb.Peer.WholeMachine when action == :act

  def show(conn, params) do
    case LinkedEvals.answer(params, conn.assigns.peer_domains) do
      {:ok, page} -> json(conn, page)
      {:error, why} -> conn |> put_status(404) |> json(%{error: why})
    end
  end

  def act(conn, params) do
    case LinkedEvals.run(params, conn.assigns.peer_domains) do
      {:ok, page} -> json(conn, page)
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end
end
