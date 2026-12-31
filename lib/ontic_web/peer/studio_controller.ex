defmodule OnticWeb.Peer.StudioController do
  @moduledoc """
  The experiments here, to read for the owner on a linked machine (ontic.studio.linked):

    * `GET /peer/v1/operator/experiments` - one `page`: index, show with an `id`, or pair with
      an `id`, a `task` and `n`.

  `OnticWeb.LinkedEvals` reads. Trials that a linked machine runs here are
  `OnticWeb.Peer.EvalsController`.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedEvals

  def show(conn, params) do
    case LinkedEvals.answer(params, conn.assigns.peer_domains) do
      {:ok, page} -> json(conn, page)
      {:error, why} -> conn |> put_status(404) |> json(%{error: why})
    end
  end
end
