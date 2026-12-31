defmodule OnticWeb.Peer.MemoryController do
  @moduledoc """
  The facts and decisions here for the owner on a linked machine
  (ontic.web.shell.req.linked_memory):

    * `GET /peer/v1/operator/memory` - one page of `tab` facts or decisions, narrowed by the words
      `q`, a `domain` and a `review`, after the cursor `after`, of what the link may see.
    * `POST /peer/v1/operator/memory` - one tap of the owner on a fact: `id`, `ask` and the version
      `seen`, with `value` for a correction and `change` for Undo.

  `OnticWeb.LinkedMemory` reads and acts.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedMemory

  def index(conn, params), do: json(conn, LinkedMemory.answer(params, conn.assigns.peer_domains))

  def act(conn, params) do
    case LinkedMemory.run(params, conn.assigns.peer_domains) do
      {:ok, done} -> json(conn, done)
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end
end
